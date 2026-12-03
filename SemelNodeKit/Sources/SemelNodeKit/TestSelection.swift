//
//  TestSelection.swift
//  SemelNodeKit
//
//  The test classes a run may take as a node: what the Swift toolchain's test walk admits
//  and the Apple platform's test runner runs (B-172). Here because neither package depends
//  on the other, and a value two toolchains exchange is typed, not a list in text.
//

import Foundation

public struct TestSelection: PolySerializable, Equatable {
    public static let kind: UInt = 57

    /// As `xctest -XCTest` takes them, `SparkyKitTests.AppLockTests`, sorted and unique.
    public let classes: [String]
    /// How many test classes the walk saw, admitted or not: what the run's result line
    /// reports beside how many it ran.
    public let classesSeen: Int

    public init(classes: [String], classesSeen: Int) {
        self.classes = Array(Set(classes)).sorted()
        self.classesSeen = classesSeen
    }
}
