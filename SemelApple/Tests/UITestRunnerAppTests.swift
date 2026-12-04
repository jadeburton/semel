//
//  UITestRunnerAppTests.swift
//  SemelAppleTests
//
//  The UI-test runner's files (UITestRunnerApp.swift), from this machine's simulator
//  platform, as Xcode makes `<Bundle>-Runner.app` of them.
//

@testable import SemelApple
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class UITestRunnerAppTests: SemelAppleTestCase {

    private let runner = ToolDescriptor(name: "XCTRunner", version: "test", platform: "macOS", architecture: "arm64", recursiveHash: nil)

    private func configuration(_ extra: [String]) throws -> NodeValue {
        .value(try (["toolDescriptor.name=\(runner.name)", "toolDescriptor.version=\(runner.version)",
                     "toolDescriptor.platform=\(runner.platform)", "toolDescriptor.architecture=\(runner.architecture)"]
                    + extra).joined(separator: "\n").intern())
    }

    /// The executable is the platform's, the plist names the runner and its identifier and
    /// keeps the iPhone alone, and the PkgInfo is the platform's.
    func test_theRunnerIsThePlatformsNamedForTheBundle() throws {
        let path = try XCTUnwrap(AppleToolDiscovery.simulatorRunnerPath(), "no iOS simulator platform here")
        ToolRunnerRegistry.instance.registerTool(descriptor: runner, toolExecutor: try LocalFileSystemTool(localPath: path))
        let node = try UITestRunnerApp(thisNode: NodeRecord(id: 1, kind: UITestRunnerApp.kind))

        let output = try node.process(input: ProcessInput(inputValues: [
            UITestRunnerApp.configuration: ["config": try configuration(["name=AppUITests-Runner",
                                                                         "bundleIdentifier=com.example.AppUITests.xctrunner",
                                                                         "deviceFamilies=1"])],
        ])).outputValues

        let executable = Data(try XCTUnwrap(output[UITestRunnerApp.executable]).expectValue().resolve())
        XCTAssertEqual(executable, try Data(contentsOf: URL(fileURLWithPath: path)))
        let plistData = Data(try XCTUnwrap(output[UITestRunnerApp.infoPlist]).expectValue().resolve())
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "AppUITests-Runner")
        XCTAssertEqual(plist["CFBundleName"] as? String, "AppUITests-Runner")
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "com.example.AppUITests.xctrunner")
        XCTAssertEqual(plist["UIDeviceFamily"] as? [Int], [1])
        XCTAssertFalse(String(decoding: plistData, as: UTF8.self).contains("$("), "a setting left unfilled")
        let pkgInfo = Data(try XCTUnwrap(output[UITestRunnerApp.pkgInfo]).expectValue().resolve())
        XCTAssertEqual(String(decoding: pkgInfo, as: UTF8.self), "APPL????")
    }

    /// The plist is the same bytes on every run: a value its key promises.
    func test_thePlistIsTheSameEveryTime() throws {
        let template = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "$(WRAPPEDPRODUCTNAME)", "B": 1, "A": [2, 3],
                                                                             "C": ["Z": 1, "Y": 2]],
                                                          format: .binary, options: 0)
        let configuration = try UITestRunnerAppConfiguration(properties: ["toolDescriptor.name": "XCTRunner", "toolDescriptor.version": "1",
                                                                          "toolDescriptor.platform": "macOS", "toolDescriptor.architecture": "arm64",
                                                                          "name": "R", "bundleIdentifier": "r.xctrunner"])
        let first = try UITestRunnerApp.infoPlist(from: template, configuration: configuration)
        for _ in 0..<5 {
            XCTAssertEqual(try UITestRunnerApp.infoPlist(from: template, configuration: configuration), first)
        }
    }

    /// A runner needs a name and an identifier.
    func test_aRunnerWithoutANameIsAnError() {
        XCTAssertThrowsError(try UITestRunnerAppConfiguration(properties: ["toolDescriptor.name": "XCTRunner", "toolDescriptor.version": "1",
                                                                           "toolDescriptor.platform": "macOS", "toolDescriptor.architecture": "arm64",
                                                                           "bundleIdentifier": "r.xctrunner"]))
    }
}
