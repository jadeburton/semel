//
//  MachineQueryTests.swift
//  SemelNodeKitTests
//
//  A question about the installed toolchain is asked of the machine once per process:
//  tool discovery asks it every time an engine starts, and a test process starts one per
//  test.
//

@testable import SemelNodeKit
import Foundation
import XCTest

final class MachineQueryTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-machine-query-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        folder = nil
        try super.tearDownWithError()
    }

    /// A tool that appends a line to a log beside it each time it runs, and answers with
    /// how many runs the log then holds.
    private func countingTool() throws -> (tool: String, log: URL) {
        let log  = folder.appendingPathComponent("runs.log")
        let tool = folder.appendingPathComponent("counting-tool")
        try """
            #!/bin/sh
            echo run >> '\(log.path)'
            wc -l < '\(log.path)' | tr -d ' '
            """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return (tool.path, log)
    }

    private func runs(in log: URL) throws -> Int {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
    }

    func test_aToolchainQuestionRunsTheToolOnceAndAnswersTheSameAfter() throws {
        let (tool, log) = try countingTool()

        let first  = MachineQuery.toolchainAnswer(of: tool, ["--version"])
        let second = MachineQuery.toolchainAnswer(of: tool, ["--version"])

        XCTAssertEqual(first, "1")
        XCTAssertEqual(second, "1")
        XCTAssertEqual(try runs(in: log), 1)
    }

    func test_otherArgumentsAreAnotherQuestion() throws {
        let (tool, log) = try countingTool()

        XCTAssertEqual(MachineQuery.toolchainAnswer(of: tool, ["--version"]), "1")
        XCTAssertEqual(MachineQuery.toolchainAnswer(of: tool, ["-V"]), "2")
        XCTAssertEqual(try runs(in: log), 2)
    }

    /// A tool that is not installed is not looked for twice.
    func test_noAnswerIsKeptToo() throws {
        let missing = folder.appendingPathComponent("not-installed").path

        XCTAssertNil(MachineQuery.toolchainAnswer(of: missing, ["--version"]))
        try "#!/bin/sh\necho appeared\n".write(toFile: missing, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: missing)

        XCTAssertNil(MachineQuery.toolchainAnswer(of: missing, ["--version"]))
    }

    /// What can change while a process runs is asked afresh every time.
    func test_outputAsksEveryTime() throws {
        let (tool, log) = try countingTool()

        XCTAssertEqual(MachineQuery.output(of: tool, ["--version"]), "1")
        XCTAssertEqual(MachineQuery.output(of: tool, ["--version"]), "2")
        XCTAssertEqual(try runs(in: log), 2)
    }
}
