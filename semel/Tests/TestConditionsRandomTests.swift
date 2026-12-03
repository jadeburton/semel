//
//  TestConditionsRandomTests.swift
//  SemelCLITests
//
//  Which routes to random bytes the test-conditions library holds (B-172,
//  2026-12-03-semel-test-leaves-design.md). Interposing reaches only calls between images,
//  and Apple may move a route in any release, so each framework-level call a test might
//  make is checked here, in a real process, rather than the library's own functions.
//

import Foundation
import SemelNodeKit
import XCTest

/// One seed gives one sequence: two runs of a program with the same `SEMEL_RANDOM_SEED`
/// print the same values, and another seed prints others. A route that fails the first is
/// a source a test node would read without declaring.
final class TestConditionsRandomTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-random-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// Every route a Swift test reaches random bytes by.
    private static let routes = ["UUID()", "NSUUID()", "Int.random", "SystemRandomNumberGenerator", "shuffled",
                                 "arc4random", "SecRandomCopyBytes", "Curve25519.Signing", "Curve25519.KeyAgreement",
                                 "P256.Signing", "SymmetricKey", "AES.GCM.Nonce"]

    func test_oneSeedGivesTheSameValuesOnEveryRouteAndAnotherSeedOthers() throws {
        let probe = try compileProbe()

        let first  = try values(of: probe, seed: "1")
        let second = try values(of: probe, seed: "1")
        let other  = try values(of: probe, seed: "2")

        XCTAssertEqual(Set(first.keys), Set(Self.routes))
        for route in Self.routes {
            XCTAssertEqual(first[route], second[route], "\(route) is not held by the seed")
            XCTAssertNotEqual(first[route], other[route], "\(route) does not follow the seed")
        }
    }

    /// Without the variable, each call goes to the system's own generator.
    func test_withoutASeedTheSystemsGeneratorAnswers() throws {
        let probe = try compileProbe()

        let first  = try values(of: probe, seed: nil)
        let second = try values(of: probe, seed: nil)

        XCTAssertNotEqual(first["UUID()"], second["UUID()"])
    }

    // MARK: - Helpers

    /// What the probe printed, by route, run with the library and the seed.
    private func values(of probe: URL, seed: String?) throws -> [String: String] {
        var environment = ["DYLD_INSERT_LIBRARIES": try ShippedBinary.testConditionsLibrary.requirePath(),
                           "SEMEL_LOCALE": "-"]
        environment["SEMEL_RANDOM_SEED"] = seed
        let output = try run(probe.path, [], environment: environment)
        XCTAssertTrue(output.contains("semel-test-conditions: active"), "the library was not inserted:\n\(output)")
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1)
            if fields.count == 2 {
                values[String(fields[0])] = String(fields[1])
            }
        }
        return values
    }

    /// A program that prints one value from each route, a name and a tab before each.
    private func compileProbe() throws -> URL {
        let source = folder.appendingPathComponent("main.swift")
        try Data(#"""
            import CryptoKit
            import Foundation
            import Security

            func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
                bytes.map { String(format: "%02x", $0) }.joined()
            }
            var generator = SystemRandomNumberGenerator()
            var secureBytes = [UInt8](repeating: 0, count: 8)
            _ = SecRandomCopyBytes(kSecRandomDefault, secureBytes.count, &secureBytes)
            let values: [(String, String)] = [
                ("UUID()", UUID().uuidString),
                ("NSUUID()", NSUUID().uuidString),
                ("Int.random", String(Int.random(in: 0..<1_000_000_000))),
                ("SystemRandomNumberGenerator", String(generator.next())),
                ("shuffled", "\(Array(0..<10).shuffled())"),
                ("arc4random", String(arc4random())),
                ("SecRandomCopyBytes", hex(secureBytes)),
                ("Curve25519.Signing", hex(Curve25519.Signing.PrivateKey().rawRepresentation)),
                ("Curve25519.KeyAgreement", hex(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)),
                ("P256.Signing", hex(P256.Signing.PrivateKey().rawRepresentation)),
                ("SymmetricKey", SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }),
                ("AES.GCM.Nonce", hex(AES.GCM.Nonce())),
            ]
            for (route, value) in values {
                print("\(route)\t\(value)")
            }

            """#.utf8).write(to: source)
        let probe = folder.appendingPathComponent("random-probe")
        _ = try run("/usr/bin/xcrun", ["swiftc", source.path, "-o", probe.path], environment: nil)
        return probe
    }

    /// What `program` printed to either stream; an error with it when it fails.
    private func run(_ program: String, _ arguments: [String], environment: [String: String]?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, given in given }
                .filter { environment["SEMEL_RANDOM_SEED"] != nil || $0.key != "SEMEL_RANDOM_SEED" }
        }
        let outputFile = folder.appendingPathComponent("run-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: outputFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outputFile)
        process.standardOutput = handle
        process.standardError  = handle
        try process.run()
        process.waitUntilExit()
        try handle.close()
        let output = String(decoding: try Data(contentsOf: outputFile), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw ProbeError.failed(command: ([program] + arguments).joined(separator: " "), output: output)
        }
        return output
    }

    private enum ProbeError: Error {
        case failed(command: String, output: String)
    }
}
