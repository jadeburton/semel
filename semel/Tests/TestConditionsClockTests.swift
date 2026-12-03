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

    /// Every route a Swift test reads a file's times by.
    private static let fileRoutes = ["attributesOfItem.modificationDate", "attributesOfItem.creationDate",
                                     "resourceValues.contentModificationDate", "resourceValues.creationDate",
                                     "resourceValues.attributeModificationDate", "contentsOfDirectory.contentModificationDate",
                                     "enumerator.contentModificationDate", "stat.st_mtime"]

    /// A file written in a run reads as written at the run's time, by every route; a time a
    /// program sets reads back as it was set.
    func test_aFileWrittenInARunReadsAsWrittenAtTheRunsTime() throws {
        let probe = try ConditionsProbe(source: Self.fileSource, in: folder)

        let values = try probe.values(["SEMEL_CLOCK_START": String(Int(Self.start)), "SEMEL_CLOCK_SHIFT": nil,
                                       "PROBE_FOLDER": folder.appendingPathComponent("files").path])

        for route in Self.fileRoutes {
            let seconds = try XCTUnwrap(values[route].flatMap(Double.init), "\(route): \(values)")
            XCTAssertGreaterThanOrEqual(seconds, Self.start - 1, route)
            XCTAssertLessThan(seconds, Self.start + Self.runningSlack, route)
        }
        for route in ["setAttributes", "setResourceValues", "utimes"] {
            let seconds = try XCTUnwrap(values[route].flatMap(Double.init), "\(route): \(values)")
            XCTAssertEqual(seconds, Self.start - Self.day, accuracy: 1, route)
        }
    }

    /// A program that writes a file and prints its times from each route, then sets a day
    /// before the start by three routes and prints what reads back.
    private static let fileSource = #"""
        import Foundation

        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PROBE_FOLDER"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("written")
        try Data("x".utf8).write(to: file)
        func seconds(_ date: Date?) -> String { date.map { String($0.timeIntervalSince1970) } ?? "nil" }

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .attributeModificationDateKey]
        let resources = try file.resourceValues(forKeys: keys)
        let listed = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        let enumerated = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])!
            .compactMap { $0 as? URL }
        var status = stat()
        stat(file.path, &status)
        let values: [(String, String)] = [
            ("attributesOfItem.modificationDate", seconds(attributes[.modificationDate] as? Date)),
            ("attributesOfItem.creationDate", seconds(attributes[.creationDate] as? Date)),
            ("resourceValues.contentModificationDate", seconds(resources.contentModificationDate)),
            ("resourceValues.creationDate", seconds(resources.creationDate)),
            ("resourceValues.attributeModificationDate", seconds(resources.attributeModificationDate)),
            ("contentsOfDirectory.contentModificationDate",
             seconds(try listed.first!.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)),
            ("enumerator.contentModificationDate",
             seconds(try enumerated.first!.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)),
            ("stat.st_mtime", String(Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1e9)),
        ]
        for (route, value) in values {
            print("\(route)\t\(value)")
        }

        let dayBefore = Date(timeIntervalSince1970: Double(ProcessInfo.processInfo.environment["SEMEL_CLOCK_START"]!)! - 86_400)
        let first = folder.appendingPathComponent("set-by-attributes")
        try Data("x".utf8).write(to: first)
        try FileManager.default.setAttributes([.modificationDate: dayBefore], ofItemAtPath: first.path)
        print("setAttributes\t\(seconds(try FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date))")

        var second = folder.appendingPathComponent("set-by-resources")
        try Data("x".utf8).write(to: second)
        var resourceValues = URLResourceValues()
        resourceValues.contentModificationDate = dayBefore
        try second.setResourceValues(resourceValues)
        second.removeAllCachedResourceValues()
        print("setResourceValues\t\(seconds(try second.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))")

        let third = folder.appendingPathComponent("set-by-utimes")
        try Data("x".utf8).write(to: third)
        var times = [timeval(tv_sec: Int(dayBefore.timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: Int(dayBefore.timeIntervalSince1970), tv_usec: 0)]
        utimes(third.path, &times)
        var thirdStatus = stat()
        stat(third.path, &thirdStatus)
        print("utimes\t\(Double(thirdStatus.st_mtimespec.tv_sec))")

        """#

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
