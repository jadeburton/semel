//
//  MachineQuery.swift
//  SemelNodeKit
//
//  Asking the machine a question at launch: where a tool is, what version it reports,
//  which SDK is installed. The answers describe the host, not a node's inputs, and they
//  are the one process launch besides the sandboxed tool runner that the design accepts —
//  `HermeticityTests` holds every other file to that. A toolchain package puts its own
//  questions through here (`xcrun --find`, `<tool> --version`) rather than launching a
//  process of its own.
//

import Foundation

public enum MachineQuery {

    /// Runs the executable at `launchPath` with `arguments` and returns its trimmed
    /// standard output, or nil if there is no such executable, it exits non-zero or it
    /// prints nothing. Standard error is discarded: a question the machine cannot answer
    /// has no answer, and the caller decides what that means.
    ///
    /// What this inherits from the environment — `DEVELOPER_DIR`, `SDKROOT` — is how the
    /// machine's toolchain is selected, and it is why the SDK it yields is not a graph
    /// input (B-47).
    public static func output(of launchPath: String, _ arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: launchPath) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError  = Pipe()

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    /// What `output(of:_:)` answers, asked once per process: for a question about the
    /// installed toolchain — where a tool is, which version it reports, which SDK is
    /// installed — whose answer cannot change while the process runs against it.
    ///
    /// Tool discovery asks every such question each time an engine starts. A server starts
    /// one engine, but a test process starts one per test, and a dozen tool launches
    /// (`xcrun --find`, `xcodebuild -version`, `<tool> --version`) took five seconds of
    /// every test that made an engine once the toolchains were registered. A question whose
    /// answer can change mid-process — which simulators exist, which identities a keychain
    /// holds — goes to `output(of:_:)` instead.
    public static func toolchainAnswer(of launchPath: String, _ arguments: [String]) -> String? {
        toolchainAnswers.answer(to: [launchPath] + arguments) {
            output(of: launchPath, arguments)
        }
    }

    private static let toolchainAnswers = Answers()

    /// Answers by question, a question being the launch path and its arguments. A missing
    /// answer is kept too: a tool that is not installed is not looked for twice. Engines
    /// start concurrently in tests, so the memo is locked; two first askers may both run
    /// the query, and they get the same answer.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var byQuestion: [[String]: String?] = [:]

        func answer(to question: [String], asking: () -> String?) -> String? {
            if let known = lock.withLock({ byQuestion[question] }) {
                return known
            }
            let answer = asking()
            lock.withLock { byQuestion[question] = answer }
            return answer
        }
    }

    /// The developer folder the machine's toolchain is found in — what `xcode-select -p`
    /// answers, which is `DEVELOPER_DIR` when this process has one and the folder
    /// `xcode-select` names when it does not — or nil on a machine without one. Asked once
    /// per process, as tool discovery asks `xcrun --find`, so it names the Xcode the
    /// discovered tools came from; every tool run is given it (`LocalFileSystemTool`).
    public static let developerDirectory: String? = output(of: "/usr/bin/xcode-select", ["-p"])

    /// The host as a tool descriptor names it: `macOS` for Darwin, otherwise the kernel's
    /// own name.
    public static var hostPlatform: String {
        let sysname = uname().sysname
        return sysname == "Darwin" ? "macOS" : sysname
    }

    /// How many cores the engine may keep busy. Scheduling reads it; no node's output
    /// depends on it.
    public static var activeProcessorCount: Int {
        ProcessInfo.processInfo.activeProcessorCount
    }

    /// The host's processor architecture as the kernel reports it: `arm64`, `x86_64`.
    public static var hostArchitecture: String {
        uname().machine
    }

    private static func uname() -> (sysname: String, machine: String) {
        var info = utsname()
        Foundation.uname(&info)
        return (string(from: &info.sysname), string(from: &info.machine))
    }

    private static func string<T>(from field: inout T) -> String {
        withUnsafePointer(to: &field) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
        }
    }
}
