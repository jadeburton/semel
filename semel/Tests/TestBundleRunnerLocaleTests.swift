//
//  TestBundleRunnerLocaleTests.swift
//  SemelCLITests
//
//  A test bundle run for real by TestBundleRunner: `xctest`, under the launcher and with the
//  library this package builds beside its test bundles (B-172). Here rather than in
//  SemelApple's tests because the library is a product of this package, built beside its
//  executables, and SemelApple's own build has neither it nor the launcher.
//

@testable import SemelApple
import Foundation
import SemelDatabaseModels
import SemelNodeKit
import XCTest

/// Foundation's locale is the user's — region and languages, from their preferences, not
/// from `LANG` — unless the run sets it. A test that formats a number then passes on one
/// machine and fails on the next, from a cache entry that says it passed. The node fixes
/// it: `Locale.current` is `en_US` in every run, whatever this machine's user chose.
///
/// On a machine whose region is not one with a decimal point, or whose first language is
/// not English, this fails without the library; on a machine set up as `en_US` it passes
/// either way, and proves only that the run works.
final class TestBundleRunnerLocaleTests: XCTestCase {

    private var userStore: DataObjectStore!
    private var userRegistry: ToolRunnerRegistry!
    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        userStore    = DataObjectStore.shared
        userRegistry = ToolRunnerRegistry.instance
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-locale-probe-\(UUID().uuidString)")
        DataObjectStore.shared      = DataObjectStore(storeRoot: folder.appendingPathComponent("store", isDirectory: true))
        ToolRunnerRegistry.instance = ToolRunnerRegistry()
        try TypeRegistry.register(types: [TreeManifest.self, ErrorDocument.self])
    }

    override func tearDown() {
        DataObjectStore.shared      = userStore
        ToolRunnerRegistry.instance = userRegistry
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func test_aTestBundleRunsInTheUSLocaleWhateverTheMachinesUserChose() throws {
        let bundle = try compileProbe()
        let xctest = try run("/usr/bin/xcrun", ["--find", "xctest"])
        let descriptor = ToolDescriptor(name: "xctest", version: "probe", platform: "macOS",
                                        architecture: MachineQuery.hostArchitecture, recursiveHash: nil)
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: try LocalFileSystemTool(localPath: xctest))
        let configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            """
        let executable = bundle.appendingPathComponent("Contents/MacOS/LocaleProbe")
        let tree = TreeManifest(entries: [TreeManifestEntry(path: "Contents/MacOS/LocaleProbe",
                                                            hash: try DataObjectStore.shared.store(fileAt: executable),
                                                            mode: 0o755)])
        let node = try TestBundleRunner(thisNode: NodeRecord(id: 1, kind: TestBundleRunner.kind))

        let output = try node.process(input: ProcessInput(inputValues: [
            TestBundleRunner.configuration: ["configuration": .value(try configuration.intern())],
            TestBundleRunner.bundle:        ["LocaleProbe.xctest": .value(try tree.toJSON().intern())],
            TestBundleRunner.classes:       [:],
        ]))

        let log = try XCTUnwrap(output.outputValues[TestBundleRunner.infoLog]).expectValue().resolveAsString()
        guard case .value(let result)? = output.outputValues[TestBundleRunner.result] else {
            return XCTFail("the probe failed:\n\(log)")
        }
        XCTAssertEqual(try result.resolveAsString(), "LocaleProbe.xctest: 1 tests passed.\n", log)
    }

    // MARK: - Helpers

    /// A bundle of one test that asserts the locale, compiled as SwiftPM would, without its
    /// Info.plist, which `xctest` does not need.
    private func compileProbe() throws -> URL {
        let source = folder.appendingPathComponent("LocaleProbe.swift")
        try Data("""
            import Foundation
            import XCTest

            final class LocaleProbe: XCTestCase {
                func test_theLocaleIsTheUSLocale() {
                    XCTAssertEqual(Locale.current.decimalSeparator, ".", Locale.current.identifier)
                    XCTAssertTrue(Locale.preferredLanguages.first?.hasPrefix("en") == true, "\\(Locale.preferredLanguages)")
                }
            }

            """.utf8).write(to: source)
        let bundle = folder.appendingPathComponent("LocaleProbe.xctest")
        let executableFolder = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: executableFolder, withIntermediateDirectories: true)
        let platform = try run("/usr/bin/xcrun", ["--show-sdk-platform-path"])
        let frameworks = "\(platform)/Developer/Library/Frameworks"
        let libraries  = "\(platform)/Developer/usr/lib"
        _ = try run("/usr/bin/xcrun", ["swiftc", "-parse-as-library", "-emit-library", "-Xlinker", "-bundle",
                                       "-module-name", "LocaleProbe", "-F", frameworks, "-I", libraries, "-L", libraries,
                                       "-Xlinker", "-rpath", "-Xlinker", frameworks, "-Xlinker", "-rpath", "-Xlinker", libraries,
                                       source.path, "-o", executableFolder.appendingPathComponent("LocaleProbe").path])
        return bundle
    }

    /// What `program` printed, trimmed; an error with what it said when it fails.
    private func run(_ program: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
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
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum ProbeError: Error {
        case failed(command: String, output: String)
    }
}
