//
//  TestConditionsClockTests.swift
//  SemelCLITests
//
//  Where the test-conditions library starts the wall clock (B-172,
//  2026-12-03-semel-test-leaves-design.md): at SEMEL_CLOCK_START, then running in real
//  time, on every route a Swift test reads it by.
//

import Foundation
import XCTest

final class TestConditionsClockTests: XCTestCase {

    private var folder: URL!

    /// 2026-01-01T00:00:00Z.
    private static let start = 1_767_225_600.0
    /// How long a probe may take to start and read, in seconds: the clock runs from the start.
    private static let runningSlack = 30.0
    /// A day, the verifier's kind of shift.
    private static let day = 86_400.0

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-clock-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// Every route a Swift test reads the wall clock by.
    private static let routes = ["Date()", "Date.now", "CFAbsoluteTimeGetCurrent", "time", "gettimeofday", "clock_gettime"]

    /// Each route reads the start, give or take the probe's own running time, and the
    /// clock runs: a later read is later.
    func test_everyRouteReadsTheStartAndTheClockRunsOn() throws {
        let probe = try ConditionsProbe(source: Self.source, in: folder)

        let values = try probe.values(["SEMEL_CLOCK_START": String(Int(Self.start)), "SEMEL_CLOCK_SHIFT": nil])

        for route in Self.routes {
            let seconds = try XCTUnwrap(values[route].flatMap(Double.init), "\(route): \(values)")
            XCTAssertGreaterThanOrEqual(seconds, Self.start, route)
            XCTAssertLessThan(seconds, Self.start + Self.runningSlack, route)
        }
        let first = try XCTUnwrap(values["Date()"].flatMap(Double.init))
        let later = try XCTUnwrap(values["Date() after 50 ms"].flatMap(Double.init))
        XCTAssertGreaterThanOrEqual(later - first, 0.05)
    }

    /// The verifier's shift moves the clock from the start.
    func test_aShiftMovesTheClockFromTheStart() throws {
        let probe = try ConditionsProbe(source: Self.source, in: folder)

        let values = try probe.values(["SEMEL_CLOCK_START": String(Int(Self.start)),
                                       "SEMEL_CLOCK_SHIFT": String(Int(Self.day))])

        let seconds = try XCTUnwrap(values["Date()"].flatMap(Double.init))
        XCTAssertGreaterThanOrEqual(seconds, Self.start + Self.day)
        XCTAssertLessThan(seconds, Self.start + Self.day + Self.runningSlack)
    }

    /// Without a start the clock is the machine's.
    func test_withoutAStartTheClockIsTheMachines() throws {
        let probe = try ConditionsProbe(source: Self.source, in: folder)
        let before = Date().timeIntervalSince1970

        let values = try probe.values(["SEMEL_CLOCK_START": nil, "SEMEL_CLOCK_SHIFT": nil])

        let seconds = try XCTUnwrap(values["Date()"].flatMap(Double.init))
        XCTAssertGreaterThanOrEqual(seconds, before)
        XCTAssertLessThan(seconds, before + Self.runningSlack)
    }

    /// A program that prints the wall clock, in seconds since 1970, from each route.
    private static let source = #"""
        import CoreFoundation
        import Foundation

        var timeValue = timeval()
        gettimeofday(&timeValue, nil)
        var timeSpec = timespec()
        clock_gettime(CLOCK_REALTIME, &timeSpec)
        let values: [(String, Double)] = [
            ("Date()", Date().timeIntervalSince1970),
            ("Date.now", Date.now.timeIntervalSince1970),
            ("CFAbsoluteTimeGetCurrent", CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970),
            ("time", Double(time(nil))),
            ("gettimeofday", Double(timeValue.tv_sec) + Double(timeValue.tv_usec) / 1_000_000),
            ("clock_gettime", Double(timeSpec.tv_sec) + Double(timeSpec.tv_nsec) / 1_000_000_000),
        ]
        for (route, value) in values {
            print("\(route)\t\(value)")
        }
        usleep(50_000)
        print("Date() after 50 ms\t\(Date().timeIntervalSince1970)")

        """#
}
