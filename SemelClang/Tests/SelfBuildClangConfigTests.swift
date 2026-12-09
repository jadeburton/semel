//
//  SelfBuildClangConfigTests.swift
//  SemelClangTests
//
//  The clang half of SelfBuildConfigTests (SemelSwift): this repository's own semel.config
//  against what the clang preprocessor and compiler require. The tree is Swift but for a
//  few C and Objective-C targets, and a key those nodes need, missing from the file, fails
//  only the self-build of the end-to-end roster, which runs nightly. Here it fails in CI.
//

@testable import SemelClang
import Foundation
import SemelNodeKit
import XCTest

final class SelfBuildClangConfigTests: SemelClangTestCase {

    /// The repository root, found relative to this file: `swift test` runs from the
    /// package folder, not from the root that holds the config file.
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // SemelClang
            .deletingLastPathComponent()   // the repository
    }

    /// What `semel-clang`'s machine file supplies under each clang namespace, with one
    /// machine's values: the file is written by `prepare` and never committed, and the keys
    /// are what the test is about.
    private static let machineHalf = [
        "toolDescriptor.name":         "clang",
        "toolDescriptor.version":      "Apple clang version 21.0.0",
        "toolDescriptor.platform":     "macOS",
        "toolDescriptor.architecture": "arm64",
        "sdkPath":                     "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
    ]

    /// The languages of the C-family sources the tree holds, as the preprocessor names a
    /// source's language from its suffix.
    private static let languages = ["c", "objective-c"]

    /// The project file's settings under `namespace`, laid over the machine's half, as a
    /// `ConfigFilter` selects them: the prefix stripped as a whole dot-delimited segment.
    private func settings(under namespace: String) throws -> [String: String] {
        let path = Self.repositoryRoot.appendingPathComponent("semel.config").path
        let all = [String: String](plainText: try String(contentsOfFile: path, encoding: .utf8))
        let qualifier = namespace + "."
        var selected = Self.machineHalf
        for (key, value) in all where key.hasPrefix(qualifier) && key.count > qualifier.count {
            selected[String(key.dropFirst(qualifier.count))] = value
        }
        return selected
    }

    func test_thePreprocessorNamespaceSatisfiesItsConfigurationForEveryLanguageInTheTree() throws {
        let namespace     = ClangPreprocessorConfiguration.settingNamespace
        let configuration = try ClangPreprocessorConfiguration(properties: settings(under: namespace))
        for language in Self.languages {
            XCTAssertNoThrow(try configuration.standards.standard(forLanguage: language, namespace: namespace), language)
        }
    }

    func test_theCompilerNamespaceSatisfiesItsConfigurationForEveryLanguageInTheTree() throws {
        let namespace     = ClangCompilerConfiguration.settingNamespace
        let configuration = try ClangCompilerConfiguration(properties: settings(under: namespace))
        for language in Self.languages {
            XCTAssertNoThrow(try configuration.standards.standard(forLanguage: language, namespace: namespace), language)
        }
    }
}
