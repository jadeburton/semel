//
//  TestClassVerdicts.swift
//  SemelSwift
//
//  What the test walk decided about each test class, as a value: the converter reads it to
//  emit a runner for each class that may be a node, so it is typed rather than text (B-172,
//  the test-nodes design, section 3). The text a person reads is the walk's other output.
//

import Foundation
import SemelNodeKit

public struct TestClassVerdicts: PolySerializable, Equatable {
    public static let kind: UInt = 56

    /// One entry for each test class, sorted by `testClass`.
    public let classes: [ClassVerdict]
    /// Every external the walks reached that no line of the project's list matched, sorted
    /// by USR and unique: what a person is asked to classify.
    public let unclassified: [SwiftCallGraph.Symbol]

    public init(classes: [ClassVerdict], unclassified: [SwiftCallGraph.Symbol]) {
        self.classes = classes.sorted { $0.testClass < $1.testClass }
        self.unclassified = Dictionary(grouping: unclassified, by: \.usr).values.compactMap(\.first).sorted { $0.usr < $1.usr }
    }

    /// How far a class's tests are from being a function of their inputs.
    public enum Verdict: String, Codable, Equatable {
        /// Every call it reaches is pure or confined by the sandbox.
        case pure
        /// It reads the clock and nothing worse: a node while the shifted-clock runs agree.
        case clock
        /// It reads something no input declares, or calls what nobody has classified.
        case ambient
    }

    public struct ClassVerdict: Codable, Equatable {
        /// As `xctest -XCTest` wants it: `SparkyKitTests.AppLockTests`.
        public let testClass: String
        public let verdict: Verdict
        /// Qualified names from a test method to the symbol that decided the verdict, the
        /// shortest such path; empty for `pure`.
        public let path: [String]

        public init(testClass: String, verdict: Verdict, path: [String]) {
            self.testClass = testClass
            self.verdict = verdict
            self.path = path
        }
    }
}
