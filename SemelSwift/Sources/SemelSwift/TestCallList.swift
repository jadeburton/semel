//
//  TestCallList.swift
//  SemelSwift
//
//  The project's list of what its tests may call: one entry per line, written by people,
//  read by the test walk (B-172). Kept as text because people write it; the walk reads it
//  into this type once and matches externals against that.
//

import Foundation
import SemelNodeKit

/// What a symbol the walk meets outside the project's code does to a test's result.
enum TestCallClass: String, CaseIterable {
    /// Its result is a function of its arguments.
    case pure
    /// It reaches outside, and the sandbox confines it.
    case sandboxed
    /// It reads the clock.
    case clock
    /// It reads something no input declares.
    case ambient

    /// The order a class's verdict is taken in. Pure and sandboxed are one step: a confined
    /// reach fails rather than varies, so it never makes a result differ between runs.
    var severity: Int {
        switch self {
        case .pure, .sandboxed: 0
        case .clock: 1
        case .ambient: 2
        }
    }

    var verdict: TestClassVerdicts.Verdict {
        switch severity {
        case 0: .pure
        case 1: .clock
        default: .ambient
        }
    }
}

struct TestCallListError: Error, ErrorConditionConvertible, CustomStringConvertible, Equatable {
    let line: Int
    let problem: String

    var description: String {
        "the test list, line \(line): \(problem)"
    }

    var errorCondition: ErrorCondition {
        .unclassified(type: "TestCallList", description: description)
    }
}

struct TestCallList {
    private var byUSR: [String: TestCallClass] = [:]
    private var byName: [String: TestCallClass] = [:]
    /// Prefixes, longest first, so the first that matches is the most specific.
    private var prefixes: [(prefix: String, callClass: TestCallClass)] = []
    /// Prefixes of USRs, `usr:c:objc(cs)NSFileManager*`, longest first.
    private var usrPrefixes: [(prefix: String, callClass: TestCallClass)] = []

    static let usrPrefix = "usr:"

    init(text: String) throws {
        var seen: [String: (callClass: TestCallClass, line: Int)] = [:]
        for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let number = index + 1
            let words = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = words.first, !first.hasPrefix("#") else {
                continue
            }
            guard words.count >= 2 else {
                throw TestCallListError(line: number, problem: "expected `<class> <pattern>  # why`, found `\(first)`")
            }
            guard let callClass = TestCallClass(rawValue: String(first)) else {
                let known = TestCallClass.allCases.map(\.rawValue).joined(separator: ", ")
                throw TestCallListError(line: number, problem: "`\(first)` is not a class (\(known))")
            }
            let pattern = String(words[1])
            // Anything after the pattern is a comment, or a mistake that would otherwise be
            // dropped: a pattern with a space in it matches nothing and says nothing.
            if let extra = words.dropFirst(2).first, !extra.hasPrefix("#") {
                throw TestCallListError(line: number, problem: "`\(extra)` follows the pattern; a comment starts with `#`")
            }
            if let earlier = seen[pattern], earlier.callClass != callClass {
                throw TestCallListError(line: number, problem: "`\(pattern)` is already \(earlier.callClass.rawValue) on line \(earlier.line)")
            }
            seen[pattern] = (callClass, number)
            try add(pattern: pattern, callClass: callClass, line: number)
        }
        let longestFirst: ((prefix: String, callClass: TestCallClass), (prefix: String, callClass: TestCallClass)) -> Bool = {
            $0.prefix.count > $1.prefix.count || ($0.prefix.count == $1.prefix.count && $0.prefix < $1.prefix)
        }
        prefixes.sort(by: longestFirst)
        usrPrefixes.sort(by: longestFirst)
    }

    private mutating func add(pattern: String, callClass: TestCallClass, line: Int) throws {
        if pattern.hasPrefix(Self.usrPrefix) {
            let usr = String(pattern.dropFirst(Self.usrPrefix.count))
            guard !usr.isEmpty, usr != "*" else {
                throw TestCallListError(line: line, problem: "`usr:` names no USR")
            }
            // An Objective-C class's members share its USR's start, `c:objc(cs)NSFileManager`,
            // and have no module to name them by, so a prefix of a USR is how one line takes
            // a class.
            if usr.hasSuffix("*") {
                let prefix = String(usr.dropLast())
                guard !prefix.contains("*") else {
                    throw TestCallListError(line: line, problem: "`*` may only end a pattern: `\(pattern)`")
                }
                usrPrefixes.append((prefix, callClass))
                return
            }
            guard !usr.contains("*") else {
                throw TestCallListError(line: line, problem: "`*` may only end a pattern: `\(pattern)`")
            }
            byUSR[usr] = callClass
            return
        }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            guard !prefix.contains("*") else {
                throw TestCallListError(line: line, problem: "`*` may only end a pattern: `\(pattern)`")
            }
            prefixes.append((prefix, callClass))
            return
        }
        guard !pattern.contains("*") else {
            throw TestCallListError(line: line, problem: "`*` may only end a pattern: `\(pattern)`")
        }
        byName[pattern] = callClass
    }

    /// The class a line gives the symbol, nil when none matches. Most specific wins: its USR,
    /// then its exact name, then the longest prefix of its USR, then of its name.
    func classify(_ symbol: SwiftCallGraph.Symbol) -> TestCallClass? {
        if let callClass = byUSR[symbol.usr] {
            return callClass
        }
        let name = Self.name(of: symbol)
        if let callClass = byName[name] {
            return callClass
        }
        if let callClass = usrPrefixes.first(where: { symbol.usr.hasPrefix($0.prefix) })?.callClass {
            return callClass
        }
        return prefixes.first { name.hasPrefix($0.prefix) }?.callClass
    }

    /// What a pattern matches a symbol by: `Foundation.Date.init()`.
    static func name(of symbol: SwiftCallGraph.Symbol) -> String {
        symbol.module.map { "\($0).\(symbol.qualifiedName)" } ?? symbol.qualifiedName
    }
}
