//
//  TestClassLister.swift
//  SemelApple
//
//  Lists a built test bundle's test classes and writes the formula that runs each in a
//  node of its own (B-172): one `TestBundleRunner` per class, and the classes' results
//  joined into the target's one result. A class whose verdict changes, or that reads the
//  environment, then moves its own node and no other.
//
//  Why from the built bundle, by the tool SwiftPM's `swift test list` runs. Which classes a
//  bundle runs is what XCTest finds in it at run time: every `XCTestCase` subclass, through
//  any chain of base classes, in this module or another. A walk over the sources would see
//  names and guess at inheritance; `nm` over the executable sees the classes and not their
//  superclasses. `swiftpm-xctest-helper` loads the bundle with the XCTest that runs it and
//  writes the suite XCTest would run, so the list is the runs' own, and a function of the
//  bundle and the tool: sorted here, it is the same on every run.
//
//  Why formula text. A node in the graph is made from a tree of specs, and only the formula
//  holds the bundle's: the runner of a class has to be wired to the same bundle, data and
//  settings as the target's one run was, and those are expressions of the converter's
//  formula. So the converter writes a func that runs one class (`runner`, with one parameter,
//  `testClass`) and includes this node over its bundle, and this node writes the calls —
//  the same route by which a converter's formula reaches each target's compiler.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - Configuration

struct TestClassListerConfiguration {
    let toolDescriptor: ToolDescriptor

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
    }

    /// Pinned, like every Apple platform node's: under `apple.`.
    static let settingNamespace = "apple.testClassLister"
}

// MARK: - Errors

/// Why a bundle's listing gave no formula, with what was read.
enum TestClassListerError: Error, Equatable, CustomStringConvertible {
    /// The helper's file was not the suite tree it writes.
    case unreadableListing(String)
    /// A name that cannot be written into the formula: empty, a func name that is not an
    /// identifier, or a string holding a quote, a backslash or a line break.
    case unexpectedName(String)

    var description: String {
        switch self {
        case .unreadableListing(let text):
            return "swiftpm-xctest-helper wrote no test suite that can be read: \(text.prefix(200))"
        case .unexpectedName(let name):
            return "'\(name)' cannot be written into a formula"
        }
    }
}

// MARK: - Node

public struct TestClassLister: Node {
    public static let kind: UInt = 52

    // MARK: Properties and ports

    /// The func, in the formula that includes this node, that runs one class: one
    /// parameter, `testClass`, the class as XCTest names it.
    static let runnerProperty = "runner"
    /// The product the joined results are published as: `SparkyKitTests.result`.
    static let resultProperty = "result"

    static let configuration = "configuration"
    /// The `.xctest` bundle as a tree, one wire, laid under the wire's key.
    static let bundle = "bundle"
    /// The formula running each class, for an `include`.
    static let formula = "formula"
    /// What the helper printed: a log, never part of the formula.
    static let infoLog = "infoLog"

    /// The file the helper writes the suite to.
    static let listingFile = "tests.json"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(bundle)],
        outputPorts: [formula, infoLog]
    )

    /// Located beside the toolchain's `swift`, where SwiftPM finds it: `xcrun` does not
    /// know it. It answers no `--version`; the Xcode that ships it, and its XCTest, decide
    /// what it lists.
    static var finder: ToolFinder {
        ToolFinder(name: "swiftpm-xctest-helper",
                   locate: {
                       guard let swift = AppleToolDiscovery.locate("swift") else {
                           return nil
                       }
                       let helper = URL(fileURLWithPath: swift).resolvingSymlinksInPath()
                           .deletingLastPathComponent().deletingLastPathComponent()
                           .appendingPathComponent("libexec/swift/pm/swiftpm-xctest-helper").path
                       return FileManager.default.isExecutableFile(atPath: helper) ? helper : nil
                   },
                   version: { _ in AppleToolDiscovery.xcodeVersion() })
    }

    // MARK: Processing

    /// The helper binary behind the version the configuration names, and the system's
    /// build, whose XCTest loads the bundle.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        appleToolCacheKeyMaterial(try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration))
    }

    /// A failed listing belongs to the bundle.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.bundle]?.keys.min().map { .target(name: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try TestClassListerConfiguration(properties: [String: String](plainText: configurationText))
        let bundleWire = try input.onlyWire(onRequiredPort: Self.bundle)

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace:  TestClassListerConfiguration.settingNamespace)
        // Confined, in the runs' time zone and locale: loading the bundle runs its code.
        let run = try tool.execute(arguments: [bundleWire.key, Self.listingFile],
                                   environment: TestBundleRunner.environment.merging([ToolSandbox.confinementKey: "true"]) { _, confined in confined },
                                   inputFiles: try TestBundleRunner.bundleFiles(bundleWire),
                                   expectedOutputFileNames: [Self.listingFile])
        let log = run.infoOutput + run.errorOutput
        let subject = ErrorDocument.Subject.target(name: bundleWire.key)
        guard run.exitCode == 0 else {
            return .init(outputValues: [Self.formula: try run.failureDocument(tool: "swiftpm-xctest-helper", subject: subject).published(),
                                        Self.infoLog: .value(try log.intern())],
                         inputWireSpecs: [:])
        }
        guard let listing = run.outputFiles[Self.listingFile] else {
            return .init(outputValues: [Self.formula: try run.wroteNothingDocument(tool: "swiftpm-xctest-helper", paths: [Self.listingFile],
                                                                                   subject: subject).published(),
                                        Self.infoLog: .value(try log.intern())],
                         inputWireSpecs: [:])
        }
        let classes = try Self.testClasses(inListing: Data(try listing.resolveAsString().utf8))
        let text = try Self.formula(classes: classes,
                                    runner: thisNode.properties[Self.runnerProperty] ?? "",
                                    product: thisNode.properties[Self.resultProperty] ?? "",
                                    bundle: bundleWire.key)
        return .init(outputValues: [Self.formula: .value(try text.intern()), Self.infoLog: .value(try log.intern())],
                     inputWireSpecs: [:])
    }

    // MARK: The listing

    /// One suite of the helper's tree: a name, and the suites or tests under it.
    private struct Suite: Decodable {
        let name: String?
        let tests: [Suite]?
    }

    /// The classes with at least one test, as XCTest names them, sorted and once each.
    ///
    /// The helper writes XCTest's own tree: `All Tests`, then a suite per bundle, then a
    /// suite per class — `SparkyKitTests.AppLockTests` — holding its tests. A class with no
    /// test runs nothing, and is left out.
    static func testClasses(inListing data: Data) throws -> [String] {
        let root: Suite
        do {
            root = try JSONDecoder().decode(Suite.self, from: data)
        } catch {
            throw TestClassListerError.unreadableListing(String(decoding: data, as: UTF8.self))
        }
        let classSuites = (root.tests ?? []).flatMap { $0.tests ?? [] }
        let names = classSuites.filter { !($0.tests ?? []).isEmpty }.compactMap(\.name)
        return Array(Set(names)).sorted()
    }

    /// A name written into a formula string: nothing that could end the string or the line.
    private static func checkQuotable(_ name: String) throws {
        guard !name.isEmpty, !name.contains(where: { "'\\\n\r".contains($0) }) else {
            throw TestClassListerError.unexpectedName(name)
        }
    }

    /// A func name, called bare: letters, digits and `_`.
    private static func checkIdentifier(_ name: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(allowed.contains) else {
            throw TestClassListerError.unexpectedName(name)
        }
    }

    /// The product joining one run per class, each wire named by its class, in order.
    static func formula(classes: [String], runner: String, product: String, bundle: String) throws -> String {
        try checkIdentifier(runner)
        try checkQuotable(product)
        try checkQuotable(bundle)
        try classes.forEach(checkQuotable)
        let header = "// Written by TestClassLister: each test class of \(bundle) run by a node of its own.\n"
        guard !classes.isEmpty else {
            return header + "product '\(product)' = TestResultJoiner(bundle: '\(bundle)').result\n"
        }
        let wires = classes.map { "        '\($0)': \(runner)(testClass: '\($0)')" }
        return header
            + "product '\(product)' =\n    TestResultJoiner(bundle: '\(bundle)', input: [\n"
            + wires.joined(separator: ",\n")
            + "\n    ]).result\n"
    }
}
