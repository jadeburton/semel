//
//  ExplicitModulesEndToEndTests.swift
//  SemelEndToEndTests
//
//  Explicit clang modules as a user builds them (#276), on `ModuleChainApp`: how many
//  modules are built, read off `cache` at the prompt, and the `.pcm` files' bytes, read off
//  the home's object store. The roster's four builds of the same fixture compare the app
//  compiled against them; these say what the roster cannot see.
//

import Foundation
import XCTest

final class ExplicitModulesEndToEndTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(EndToEndRun.binariesAreBuilt
                          && FileManager.default.isExecutableFile(atPath: EndToEndRun.binary("semel-clang-scan").path),
                          "the executables are not built beside the test bundle")
    }

    /// What one cold build in a fresh home did: the module builds it cached, and the
    /// `.pcm` files its object store holds, by their content hashes.
    private struct Built {
        let moduleBuilds: Int
        let moduleFiles: [String]
    }

    private func build(_ run: EndToEndRun, home name: String) throws -> Built {
        let session = ServerSession(home: run.root.appendingPathComponent(name, isDirectory: true))
        try session.start()
        let output: String
        do {
            output = try EndToEndRun.run("semel", arguments: ["base \(run.base.path)", "build \(run.project.buildFolder)", "check", "cache"],
                                         environment: session.environment, timeout: run.project.buildTimeout,
                                         step: "build and cache (\(name))", serverLog: { session.logTail }).output
        } catch {
            session.killIfRunning()
            throw error
        }
        try session.stop()
        let moduleBuilds = output.components(separatedBy: "\n").filter { $0.contains(" ClangModuleBuilder ") }.count
        return Built(moduleBuilds: moduleBuilds, moduleFiles: try Self.moduleFiles(in: session.home))
    }

    /// Every object of the home's store that is a clang AST file — `CPCH`, the signature
    /// every `.pcm` opens with — by its name, the hash of its bytes.
    private static func moduleFiles(in home: URL) throws -> [String] {
        let objects = home.appendingPathComponent("objects", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: objects, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var names: [String] = []
        for case let file as URL in enumerator {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let handle = try? FileHandle(forReadingFrom: file) else {
                continue
            }
            defer { try? handle.close() }
            if (try? handle.read(upToCount: 4)) == Data("CPCH".utf8) {
                names.append(file.lastPathComponent)
            }
        }
        return names.sorted()
    }

    /// Each module is built by one node per configuration, whatever the number of sources
    /// importing it: two more `.m` files importing the same generated header add a scan
    /// each and no module build. A second cold build in a fresh home makes every `.pcm`
    /// the same bytes — each builder has refused one naming its sandbox already.
    func test_moduleBuildsDoNotGrowWithSourcesAndAreTheSameBytesInAFreshHome() throws {
        let run = try EndToEndRun(project: Projects.swiftModuleChainApp)
        defer { run.cleanUp() }
        try run.materialise()
        try run.configure()

        let first = try build(run, home: "home1")
        let again = try build(run, home: "home2")
        // A, B, C, and Foundation's closure, under the app's settings and under each of the
        // package's Objective-C targets'.
        XCTAssertGreaterThan(first.moduleBuilds, 4, "module builds: \(first.moduleBuilds)")
        XCTAssertEqual(first.moduleFiles.count, first.moduleBuilds, "one .pcm per build")
        XCTAssertEqual(again.moduleFiles, first.moduleFiles, "a second cold build makes other .pcm bytes")

        let app = run.base.appendingPathComponent(run.project.buildFolder, isDirectory: true).appendingPathComponent("App")
        for (name, function) in [("Third", "chain_third"), ("Fourth", "chain_fourth")] {
            let source = "#import \"ModuleChainApp-Swift.h\"\n\nint \(function)(void) {\n    return [[ChainSource top] value];\n}\n"
            try Data(source.utf8).write(to: app.appendingPathComponent("\(name).m"))
        }
        let more = try build(run, home: "home3")
        XCTAssertEqual(more.moduleBuilds, first.moduleBuilds, "two more sources changed the number of module builds")
        XCTAssertEqual(more.moduleFiles, first.moduleFiles)
        print("ModuleChainApp: \(first.moduleBuilds) module builds for two sources, \(more.moduleBuilds) for four")
    }
}
