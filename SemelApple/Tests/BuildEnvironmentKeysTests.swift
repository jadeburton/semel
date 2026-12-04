//
//  BuildEnvironmentKeysTests.swift
//  SemelAppleTests
//
//  The keys that say what built a bundle (BuildEnvironmentKeys.swift), as Xcode writes
//  them and App Store Connect reads them.
//

@testable import SemelApple
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class BuildEnvironmentKeysTests: SemelAppleTestCase {

    private let settings = ["toolDescriptor.name": "xcodebuild", "toolDescriptor.version": "Xcode 27.2 (27B52)",
                            "toolDescriptor.platform": "macOS", "toolDescriptor.architecture": "arm64",
                            "sdk": "iphoneos", "sdkVersion": "27.2", "sdkBuild": "24B8118", "hostOSBuild": "26B123"]

    private func process(_ settings: [String: String]) throws -> NodeValue {
        let node = try BuildEnvironmentKeys(thisNode: NodeRecord(id: 1, kind: BuildEnvironmentKeys.kind))
        let text = settings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        let output = try node.process(input: ProcessInput(inputValues: [
            BuildEnvironmentKeys.configuration: ["config": .value(try text.intern())],
        ]))
        return try XCTUnwrap(output.outputValues[BuildEnvironmentKeys.output])
    }

    /// The keys of an iPhone app Xcode 27.2 built on the iOS 27.2 SDK, as that Xcode wrote
    /// them into its plist.
    func test_theKeysSayWhatBuiltTheBundle() throws {
        let data = Data(try process(settings).expectValue().resolve())
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])

        XCTAssertEqual(plist, ["BuildMachineOSBuild": "26B123",
                               "DTCompiler": "com.apple.compilers.llvm.clang.1_0",
                               "DTPlatformBuild": "24B8118",
                               "DTPlatformVersion": "27.2",
                               "DTSDKBuild": "24B8118",
                               "DTSDKName": "iphoneos27.2",
                               "DTXcode": "2720",
                               "DTXcodeBuild": "27B52"])
    }

    /// The same bytes every time: a value its key promises.
    func test_thePlistIsTheSameEveryTime() throws {
        let first = try process(settings).expectValue()
        for _ in 0..<5 {
            XCTAssertEqual(try process(settings).expectValue(), first)
        }
    }

    /// `DTXcode` is four digits: the major version's two, then the minor's and the update's.
    func test_anXcodeVersionIsWrittenAsXcodeWritesIt() {
        func written(_ version: String) -> String? {
            BuildEnvironmentKeys.xcode(fromToolVersion: version).map { "\($0.version) \($0.build)" }
        }
        XCTAssertEqual(written("Xcode 26.6 (17F113)"), "2660 17F113")
        XCTAssertEqual(written("Xcode 16.4.1 (16F7)"), "1641 16F7")
        XCTAssertEqual(written("Xcode 9.4 (9F1027a)"), "0940 9F1027a")
        XCTAssertEqual(written("Xcode 27 (27A1)"), "2700 27A1")
        XCTAssertNil(written("Xcode 27.2"), "no build")
        XCTAssertNil(written("Apple Swift version 6.2 (swiftlang-6.2)"))
        XCTAssertNil(written("Xcode 27.12 (27B52)"), "a minor version past one digit has no spelling")
    }

    /// A machine file `prepare` has not written for it names `prepare` for what is missing,
    /// rather than leaving a key out of the plist.
    func test_aMissingMachineFactIsReported() throws {
        var missing = settings
        missing["sdkBuild"] = nil
        XCTAssertThrowsError(try process(missing)) { error in
            XCTAssertTrue("\(error)".contains("apple.buildEnvironment.sdkBuild"), "\(error)")
        }
    }

    /// What `prepare` writes for a platform comes from this machine's SDK.
    func test_prepareWritesThePlatformsSDK() throws {
        let written = AppleToolDiscovery.buildEnvironmentSettings(sdk: "iphoneos")
        try XCTSkipIf(written.isEmpty, "no iOS SDK here")
        XCTAssertEqual(written["sdk"], "iphoneos")
        XCTAssertFalse((written["sdkVersion"] ?? "").isEmpty)
        XCTAssertFalse((written["sdkBuild"] ?? "").isEmpty)
        XCTAssertEqual(written["hostOSBuild"], HostOperatingSystem.build)
    }
}
