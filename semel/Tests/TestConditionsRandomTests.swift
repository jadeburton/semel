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
        let probe = try ConditionsProbe(source: Self.source, in: folder)

        let first  = try probe.values(["SEMEL_RANDOM_SEED": "1"])
        let second = try probe.values(["SEMEL_RANDOM_SEED": "1"])
        let other  = try probe.values(["SEMEL_RANDOM_SEED": "2"])

        XCTAssertEqual(Set(first.keys), Set(Self.routes))
        for route in Self.routes {
            XCTAssertEqual(first[route], second[route], "\(route) is not held by the seed")
            XCTAssertNotEqual(first[route], other[route], "\(route) does not follow the seed")
        }
    }

    /// Without the variable, each call goes to the system's own generator.
    func test_withoutASeedTheSystemsGeneratorAnswers() throws {
        let probe = try ConditionsProbe(source: Self.source, in: folder)

        let first  = try probe.values(["SEMEL_RANDOM_SEED": nil])
        let second = try probe.values(["SEMEL_RANDOM_SEED": nil])

        XCTAssertNotEqual(first["UUID()"], second["UUID()"])
    }

    /// A program that prints one value from each route, a name and a tab before each.
    private static let source = #"""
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

        """#
}
