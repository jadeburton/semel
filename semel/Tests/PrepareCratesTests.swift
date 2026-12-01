//
//  PrepareCratesTests.swift
//  SemelCLITests
//

import Foundation
import SemelSwift
@testable import SemelSwiftTool
import XCTest

/// B-172. `prepare` finds the Rust crates packages declare, through their path
/// dependencies, and stands a placeholder where a crate's binary target names an artifact
/// for as long as SwiftPM resolves, which refuses a missing one.
final class PrepareCratesTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-swift-prepare-crates-tests/\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func folder(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The crate of a package reached only through another's path dependency is found, with
    /// its `Cargo.toml` and the artifact its binary target names.
    func test_findsACrateDeclaredByAPackageReachedThroughAPathDependency() throws {
        let app = try folder("app")
        let chat = try folder("chat")
        try "binaryTarget=OlmFFI\ncrate=rust\nsources=Cargo.toml,src/\nlibrary=olm\n"
            .write(to: chat.appendingPathComponent("semel.rust"), atomically: true, encoding: .utf8)
        let summaries = [PackageSummary(name: "App", folder: app, pathDependencies: [chat], platforms: [:])]
        let summarize: (URL) throws -> PackageSummary = { folder in
            PackageSummary(name: "Chat", folder: folder, pathDependencies: [], platforms: [:],
                           binaryTargets: [.init(name: "OlmFFI", path: "Frameworks/OlmFFI.xcframework")])
        }

        let crates = try Preparation.declaredCrates(reachedFrom: summaries, summarize: summarize)

        XCTAssertEqual(crates, [DeclaredCrate(package: chat.standardizedFileURL,
                                              manifest: chat.appendingPathComponent("rust/Cargo.toml").standardizedFileURL,
                                              artifact: chat.appendingPathComponent("Frameworks/OlmFFI.xcframework").standardizedFileURL)])
    }

    /// The placeholder and every folder made for it go again; an artifact that is there is
    /// left alone.
    func test_aPlaceholderStandsWhereNoArtifactIsAndGoesWithTheFoldersMadeForIt() throws {
        let chat = try folder("chat")
        let missing = chat.appendingPathComponent("Frameworks/OlmFFI.xcframework")
        let present = try folder("other/Present.xcframework")
        let crates = [DeclaredCrate(package: chat, manifest: chat, artifact: missing),
                      DeclaredCrate(package: chat, manifest: chat, artifact: present)]

        let placed = try Preparation.placeArtifactPlaceholders(for: crates)

        XCTAssertTrue(FileManager.default.fileExists(atPath: missing.appendingPathComponent("Info.plist").path))
        Preparation.removeArtifactPlaceholders(placed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chat.appendingPathComponent("Frameworks").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: present.path))
    }
}
