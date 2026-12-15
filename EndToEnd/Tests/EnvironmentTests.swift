//
//  EnvironmentTests.swift
//  SemelEndToEndTests
//

import XCTest

final class EnvironmentTests: XCTestCase {

    /// `newRoot` sweeps the roots' folder (`/tmp/semel-tests`, or `SEMEL_E2E_ROOT`) for
    /// entries an earlier run left behind. A stale one (older than the day-long grace
    /// period) must go; anything fresher, including a run someone is still inspecting,
    /// must not be touched.
    func test_newRootRemovesSiblingsOlderThanADayButKeepsFresherOnes() throws {
        let base = EndToEndEnvironment.rootBase
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let stale = base.appendingPathComponent("stale-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let twoDaysAgo = Date().addingTimeInterval(-2 * 24 * 60 * 60)
        try FileManager.default.setAttributes(
            [.creationDate: twoDaysAgo, .modificationDate: twoDaysAgo], ofItemAtPath: stale.path)

        let fresh = base.appendingPathComponent("fresh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: fresh)
        }

        let root = try EndToEndEnvironment.newRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    /// `SEMEL_E2E_EXPLICIT_MODULES` sets both keys in place of what the project's config
    /// said, and takes the comments that spoke of the old lines with them (#276).
    func test_settingExplicitModulesReplacesTheLinesAndTheirComments() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("explicit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
        }
        let config = folder.appendingPathComponent("semel.config")
        try Data("""
            // the project's choice of standard
            clang.preprocessor.cStandard=gnu11
            // each clang module built once
            clang.preprocessor.explicitModules=true

            swift.compiler.target=arm64-apple-macosx14.0
            // each clang module built once
            swift.compiler.explicitModules=true

            """.utf8).write(to: config)

        try EndToEndRun.setExplicitModules(false, in: folder)

        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), """
            // the project's choice of standard
            clang.preprocessor.cStandard=gnu11

            swift.compiler.target=arm64-apple-macosx14.0
            clang.preprocessor.explicitModules=false
            swift.compiler.explicitModules=false

            """)
    }
}
