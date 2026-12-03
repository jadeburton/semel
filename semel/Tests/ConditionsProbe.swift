//
//  ConditionsProbe.swift
//  SemelCLITests
//
//  A program compiled for a test, and run with the test-conditions library inserted: what
//  it prints, a name and a tab before each value, is what a test run would have read
//  (B-172). The library's replacements reach only calls between images, so they are
//  checked from a real process rather than by calling the library's own functions.
//

import Foundation
import SemelNodeKit
import XCTest

struct ConditionsProbe {

    let program: URL
    private let folder: URL

    /// Compiles `source`, a Swift program, in `folder`.
    init(source: String, in folder: URL) throws {
        self.folder = folder
        let sourceFile = folder.appendingPathComponent("main.swift")
        try Data(source.utf8).write(to: sourceFile)
        program = folder.appendingPathComponent("probe")
        _ = try Self.run("/usr/bin/xcrun", ["swiftc", sourceFile.path, "-o", program.path], environment: nil, in: folder)
    }

    /// What the probe printed, by name, run with the library and `conditions`; a condition
    /// whose value is nil is left out of the environment altogether. Confined, it runs as a
    /// test bundle's run does: under Semel's launcher and `ToolSandbox.confinementProfile`,
    /// writing only in `folder`; `profile` stands in for that profile.
    func values(_ conditions: [String: String?], confined: Bool = false,
                profile: String = ToolSandbox.confinementProfile) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_INSERT_LIBRARIES"] = try ShippedBinary.testConditionsLibrary.requirePath()
        environment["SEMEL_LOCALE"] = "-"
        for (name, value) in conditions {
            environment[name] = value
        }
        let output: String
        if confined {
            let userFolders = ToolSandbox.userWritableFolders
            let sandbox = (realpath(folder.path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            }) ?? folder.path
            output = try Self.run(try ShippedBinary.confiningLauncher.requirePath(),
                                  ["-t", "300", "-p", profile, "-D", "SANDBOX=\(sandbox)",
                                   "-D", "USER_TEMP=\(userFolders.temporary)", "-D", "USER_CACHE=\(userFolders.cache)",
                                   program.path],
                                  environment: environment, in: folder)
        } else {
            output = try Self.run(program.path, [], environment: environment, in: folder)
        }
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

    /// What `program` printed to either stream; an error with it when it fails.
    private static func run(_ program: String, _ arguments: [String], environment: [String: String]?,
                            in folder: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let environment {
            process.environment = environment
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
            throw ConditionsProbeError.failed(command: ([program] + arguments).joined(separator: " "), output: output)
        }
        return output
    }
}

enum ConditionsProbeError: Error {
    case failed(command: String, output: String)
}
