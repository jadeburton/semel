//
//  TestConditionsPerTestSeedTests.swift
//  SemelCLITests
//
//  In an XCTest run the test-conditions library starts its generator again at each test,
//  from the seed and the test's name (B-172, 2026-12-03-semel-test-leaves-design.md): what a
//  test draws is the same whether it runs alone or after others, and after one that failed,
//  since XCTest itself draws when it records a failure. Checked in a real `xctest` run of a
//  bundle compiled here.
//

import Foundation
import SemelNodeKit
import XCTest

final class TestConditionsPerTestSeedTests: XCTestCase {

    private var folder: URL!
    private var bundle: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-seed-bundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        bundle = try Self.compileBundle(in: folder)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// The drawing test's values are the same alone and after a test that draws and fails;
    /// another seed gives others.
    func test_aTestDrawsTheSameAloneAndAfterAFailingTest() throws {
        let alone = try drawn(seed: "1", selection: "Draws.DrawingTests")
        let afterAFailure = try drawn(seed: "1", selection: "Draws.AFailingTests,Draws.DrawingTests")
        let otherSeed = try drawn(seed: "2", selection: "Draws.DrawingTests")

        XCTAssertEqual(afterAFailure, alone)
        XCTAssertNotEqual(otherSeed, alone)
    }

    /// The values the drawing test printed, in a run of `selection` with `seed`.
    private func drawn(seed: String, selection: String) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_INSERT_LIBRARIES"] = try ShippedBinary.testConditionsLibrary.requirePath()
        environment["SEMEL_RANDOM_SEED"] = seed
        environment["SEMEL_LOCALE"] = "-"
        let output = try Self.run(try Self.xctestPath(), ["-XCTest", selection, bundle.path], environment: environment)
        XCTAssertTrue(output.contains("semel-test-conditions: active"), "the library was not inserted:\n\(output)")
        return try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix("drawn\t") }.map(String.init), output)
    }

    /// A test that draws and fails, and one that prints what it draws.
    private static let source = """
        import Foundation
        import XCTest

        final class AFailingTests: XCTestCase {
            func test_drawsAndFails() {
                _ = (0..<5).map { _ in UUID() }
                XCTFail("on purpose")
            }
        }

        final class DrawingTests: XCTestCase {
            func test_draws() {
                print("drawn\\t\\(UUID().uuidString)\\t\\(Int.random(in: 0..<1_000_000))")
            }
        }

        """

    /// `Draws.xctest` in `folder`, linked against the platform's XCTest.
    private static func compileBundle(in folder: URL) throws -> URL {
        let sourceFile = folder.appendingPathComponent("Draws.swift")
        try Data(source.utf8).write(to: sourceFile)
        let bundle = folder.appendingPathComponent("Draws.xctest")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: [String: String] = ["CFBundleExecutable": "Draws", "CFBundleIdentifier": "semel.draws", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let platform = try run("/usr/bin/xcrun", ["--show-sdk-platform-path"], environment: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let frameworks = "\(platform)/Developer/Library/Frameworks"
        let libraries = "\(platform)/Developer/usr/lib"
        _ = try run("/usr/bin/xcrun", ["swiftc", "-parse-as-library", "-emit-library", "-Xlinker", "-bundle", "-module-name", "Draws",
                                       sourceFile.path, "-F", frameworks, "-I", libraries, "-L", libraries, "-framework", "XCTest",
                                       "-Xlinker", "-rpath", "-Xlinker", frameworks, "-Xlinker", "-rpath", "-Xlinker", libraries,
                                       "-o", contents.appendingPathComponent("MacOS/Draws").path],
                    environment: nil)
        return bundle
    }

    private static func xctestPath() throws -> String {
        try run("/usr/bin/xcrun", ["--find", "xctest"], environment: nil).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What `program` printed to either stream, whatever its exit status: a run with a
    /// failing test exits non-zero.
    private static func run(_ program: String, _ arguments: [String], environment: [String: String]?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
