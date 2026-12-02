//
//  TestCallWalkerTests.swift
//  SemelSwiftTests
//
//  The walk that decides which test classes may be a node (B-172): hand-built call graphs
//  and lists, since what reads a real index store is another node's.
//

@testable import SemelSwift
import XCTest
import SemelNodeKit
import SemelDatabaseModels

final class TestCallWalkerTests: SemelSwiftTestCase {

    private typealias Symbol = SwiftCallGraph.Symbol
    private typealias Definition = SwiftCallGraph.Definition

    private static let testCase = "c:objc(cs)XCTestCase"

    private func symbol(_ usr: String, _ module: String?, _ name: String) -> Symbol {
        Symbol(usr: usr, module: module, qualifiedName: name)
    }

    private func testClass(_ name: String, module: String = "KitTests", base: String = testCase) -> SwiftCallGraph.TypeDefinition {
        .init(symbol: symbol("c:\(name)", module, name), bases: [base])
    }

    private func method(_ name: String, in container: String?, module: String = "KitTests", calls: [String] = [],
                        overrides: [String] = []) -> Definition {
        Definition(symbol: symbol("s:\(name)", module, name), container: container.map { "c:\($0)" }, calls: calls,
                   overrides: overrides)
    }

    private let dateInit = SwiftCallGraph.Symbol(usr: "s:Date.init", module: "Foundation", qualifiedName: "Date.init()")
    private let uuidInit = SwiftCallGraph.Symbol(usr: "s:UUID.init", module: "Foundation", qualifiedName: "UUID.init()")
    private let arrayAppend = SwiftCallGraph.Symbol(usr: "s:Array.append", module: "Swift", qualifiedName: "Array.append(_:)")

    private struct Output {
        let verdicts: TestClassVerdicts
        let report: String
    }

    private func walk(_ graphs: [SwiftCallGraph], list: String) throws -> Output {
        let node = try TestCallWalker(thisNode: NodeRecord(id: 1, kind: TestCallWalker.kind))
        var wires: [String: NodeValue] = [:]
        for graph in graphs {
            wires[graph.module] = .value(try graph.toJSON().intern())
        }
        let output = try node.process(input: ProcessInput(inputValues: [
            TestCallWalker.callGraphs: wires,
            TestCallWalker.list:       ["list": .value(try list.intern())],
        ]))
        let verdictsJSON = try XCTUnwrap(output.outputValues[TestCallWalker.verdicts]).expectValue().resolveAsString()
        let report = try XCTUnwrap(output.outputValues[TestCallWalker.report]).expectValue().resolveAsString()
        return Output(verdicts: try TypeRegistry.decodeAndCast(encodedJSON: verdictsJSON), report: report)
    }

    private let basicList = """
        # what Kit's tests may call
        pure Swift.*  # the standard library
        clock Foundation.Date.init()  # reads the clock
        ambient Foundation.UUID.init()  # random
        """

    func test_aClassCallingOnlyPureThingsIsPure() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("PureTests")],
            definitions: [method("testAppend", in: "PureTests", calls: [arrayAppend.usr])],
            externals: [arrayAppend])
        let output = try walk([graph], list: basicList)
        XCTAssertEqual(output.verdicts.classes, [.init(testClass: "KitTests.PureTests", verdict: .pure, path: [])])
        XCTAssertEqual(output.report, "KitTests.PureTests: pure\n")
    }

    func test_aClassReadingTheClockIsClockWithTheCallAsItsPath() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("ClockTests")],
            definitions: [method("testNow", in: "ClockTests", calls: [dateInit.usr, arrayAppend.usr])],
            externals: [dateInit, arrayAppend])
        let output = try walk([graph], list: basicList)
        XCTAssertEqual(output.verdicts.classes, [.init(testClass: "KitTests.ClockTests", verdict: .clock,
                                                      path: ["testNow", "Date.init()"])])
    }

    /// The path a person acts on: from the test through the helper two calls deep to the
    /// symbol, and the verdict is the worst reached, not the first.
    func test_anAmbientCallTwoCallsDeepIsReportedWithItsPath() throws {
        let kit = SwiftCallGraph(
            module: "Kit", types: [],
            definitions: [
                method("AppLock.isLocked", in: nil, module: "Kit", calls: [dateInit.usr]),
                method("AppLock.check", in: nil, module: "Kit", calls: ["s:AppLock.isLocked"]),
            ],
            externals: [dateInit])
        let tests = SwiftCallGraph(
            module: "KitTests", types: [testClass("AppLockTests")],
            definitions: [method("testLockAfterAMinute", in: "AppLockTests", calls: ["s:AppLock.check", uuidInit.usr])],
            externals: [uuidInit])
        let output = try walk([tests, kit], list: basicList)
        XCTAssertEqual(output.verdicts.classes, [.init(testClass: "KitTests.AppLockTests", verdict: .ambient,
                                                      path: ["testLockAfterAMinute", "UUID.init()"])])

        let withoutUUID = try walk([tests, kit], list: basicList.replacingOccurrences(of: "ambient Foundation.UUID.init()", with: "pure Foundation.UUID.init()"))
        XCTAssertEqual(withoutUUID.verdicts.classes.first?.verdict, .clock)
        XCTAssertEqual(withoutUUID.verdicts.classes.first?.path, ["testLockAfterAMinute", "AppLock.check", "AppLock.isLocked", "Date.init()"])
    }

    func test_theReportShowsTheClassesPathAndTheListLinesStillToWrite() throws {
        let unknown = symbol("s:ProcessInfo.environment", "Foundation", "ProcessInfo.environment")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("EnvTests")],
            definitions: [method("testEnv", in: "EnvTests", calls: [unknown.usr])],
            externals: [unknown])
        let output = try walk([graph], list: basicList)
        XCTAssertEqual(output.report, """
            KitTests.EnvTests: ambient: testEnv → ProcessInfo.environment

            # Not in the list; each counts as ambient until classified.
            ambient Foundation.ProcessInfo.environment  # TODO

            """)
    }

    /// A call through a protocol requirement may reach any implementation the graphs know.
    func test_dynamicDispatchReachesAnAmbientImplementation() throws {
        let requirement = symbol("s:Clocking.now", "Kit", "Clocking.now()")
        let kit = SwiftCallGraph(
            module: "Kit", types: [],
            definitions: [method("SystemClock.now", in: nil, module: "Kit", calls: [dateInit.usr], overrides: [requirement.usr])],
            externals: [dateInit])
        let tests = SwiftCallGraph(
            module: "KitTests", types: [testClass("DispatchTests")],
            definitions: [method("testNow", in: "DispatchTests", calls: [requirement.usr])],
            externals: [requirement])
        let output = try walk([tests, kit], list: basicList + "\npure Kit.Clocking.now()\n")
        XCTAssertEqual(output.verdicts.classes.first?.verdict, .clock)
        XCTAssertEqual(output.verdicts.classes.first?.path, ["testNow", "SystemClock.now", "Date.init()"])
    }

    func test_aTestBaseClassesMethodsAreRootsOfItsSubclasses() throws {
        let base = testClass("BaseTests")
        let derived = testClass("DerivedTests", base: base.symbol.usr)
        let graph = SwiftCallGraph(
            module: "KitTests", types: [base, derived],
            definitions: [method("setUp", in: "BaseTests", calls: [dateInit.usr]),
                          method("testOwn", in: "DerivedTests", calls: [arrayAppend.usr])],
            externals: [dateInit, arrayAppend])
        let output = try walk([graph], list: basicList)
        XCTAssertEqual(output.verdicts.classes.map(\.testClass), ["KitTests.BaseTests", "KitTests.DerivedTests"])
        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.clock, .clock])
        XCTAssertEqual(output.verdicts.classes.last?.path, ["setUp", "Date.init()"])
    }

    func test_aTypeNotReachingXCTestCaseIsNotATestClass() throws {
        let plain = SwiftCallGraph.TypeDefinition(symbol: symbol("c:Plain", "KitTests", "Plain"), bases: ["s:Proto"])
        let graph = SwiftCallGraph(module: "KitTests", types: [plain],
                                   definitions: [method("run", in: "Plain", calls: [dateInit.usr])], externals: [dateInit])
        XCTAssertTrue(try walk([graph], list: basicList).verdicts.classes.isEmpty)
    }

    /// Most specific wins whatever order the lines come in: a USR over a name, a name over a
    /// prefix, a longer prefix over a shorter.
    func test_theMostSpecificLineWins() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("PrecedenceTests")],
            definitions: [method("testIt", in: "PrecedenceTests", calls: [dateInit.usr])],
            externals: [dateInit])
        func verdict(_ list: String) throws -> TestClassVerdicts.Verdict? {
            try walk([graph], list: list).verdicts.classes.first?.verdict
        }
        XCTAssertEqual(try verdict("ambient Foundation.*\nclock Foundation.Date*\n"), .clock)
        XCTAssertEqual(try verdict("clock Foundation.Date*\nambient Foundation.*\n"), .clock)
        XCTAssertEqual(try verdict("pure Foundation.Date.init()\nambient Foundation.Date*\n"), .pure)
        XCTAssertEqual(try verdict("ambient Foundation.Date.init()\npure usr:s:Date.init\n"), .pure)
        XCTAssertEqual(try verdict("pure Foundation.Date.init()\nambient usr:s:Date.init\nclock Foundation.*\n"), .ambient)
    }

    func test_sandboxedCountsAsPure() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("FileTests")],
            definitions: [method("testFile", in: "FileTests", calls: [dateInit.usr])], externals: [dateInit])
        XCTAssertEqual(try walk([graph], list: "sandboxed Foundation.*").verdicts.classes.first?.verdict, .pure)
    }

    func test_aMalformedListLineIsAnErrorNamingItsNumber() throws {
        let graph = SwiftCallGraph(module: "KitTests", types: [], definitions: [], externals: [])
        let cases: [(list: String, line: Int)] = [
            ("pure Swift.*\nsometimes Foundation.Date\n", 2),
            ("\n# comment\nclock\n", 3),
            ("clock Foundation.*.Date\n", 1),
            ("pure usr:\n", 1),
            ("pure Swift.* extra words\n", 1),
            ("pure Swift.Array\nambient Swift.Array\n", 2),
        ]
        for (list, line) in cases {
            XCTAssertThrowsError(try walk([graph], list: list), list) { error in
                XCTAssertEqual((error as? TestCallListError)?.line, line, list)
                XCTAssertTrue("\(error)".contains("line \(line)"))
            }
        }
    }

    func test_everyUnmatchedExternalIsCollectedOnceAndSorted() throws {
        let unknownB = symbol("s:b", "Foundation", "B.b()")
        let unknownA = symbol("s:a", "Foundation", "A.a()")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("FirstTests"), testClass("SecondTests")],
            definitions: [method("testOne", in: "FirstTests", calls: [unknownB.usr, unknownA.usr]),
                          method("testTwo", in: "SecondTests", calls: [unknownA.usr, arrayAppend.usr])],
            externals: [unknownA, unknownB, arrayAppend])
        let output = try walk([graph], list: "pure Swift.*")
        XCTAssertEqual(output.verdicts.unclassified, [unknownA, unknownB])
        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.ambient, .ambient])
        XCTAssertTrue(output.report.hasSuffix("ambient Foundation.A.a()  # TODO\nambient Foundation.B.b()  # TODO\n"))
    }

    func test_anExternalWithNoModuleIsListedByItsUSR() throws {
        let odd = symbol("c:@F@rand", nil, "rand")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("OddTests")],
            definitions: [method("testRand", in: "OddTests", calls: [odd.usr])], externals: [odd])
        XCTAssertTrue(try walk([graph], list: "").report.contains("ambient usr:c:@F@rand  # TODO"))
    }

    /// Two ways to reach the same ambient symbol: the shorter wins, and among equals the
    /// lower USR, whatever order the graphs and the wires arrive in.
    func test_theSameInputsInAnyOrderGiveTheSameBytes() throws {
        let kit = SwiftCallGraph(
            module: "Kit", types: [],
            definitions: [method("helperB", in: nil, module: "Kit", calls: [uuidInit.usr]),
                          method("helperA", in: nil, module: "Kit", calls: [uuidInit.usr]),
                          method("deep", in: nil, module: "Kit", calls: ["s:helperA"])],
            externals: [uuidInit])
        let tests = SwiftCallGraph(
            module: "KitTests", types: [testClass("ZTests"), testClass("ATests")],
            definitions: [method("testB", in: "ZTests", calls: ["s:helperB", "s:helperA"]),
                          method("testA", in: "ATests", calls: ["s:deep", "s:helperB"])],
            externals: [])
        let extra = SwiftCallGraph(module: "Other", types: [], definitions: [], externals: [dateInit])
        let first = try walk([tests, kit, extra], list: basicList)
        XCTAssertEqual(first.verdicts.classes.map(\.testClass), ["KitTests.ATests", "KitTests.ZTests"])
        XCTAssertEqual(first.verdicts.classes.first?.path, ["testA", "helperB", "UUID.init()"])
        for order in [[kit, extra, tests], [extra, tests, kit], [kit, tests, extra]] {
            let again = try walk(order, list: basicList)
            XCTAssertEqual(again.report, first.report)
            XCTAssertEqual(try again.verdicts.toJSON(), try first.verdicts.toJSON())
        }
    }

    func test_theNodeDeclaresItsPortsAndKinds() {
        XCTAssertEqual(TestCallWalker.descriptor.outputPorts, ["verdicts", "report"])
        XCTAssertEqual(TestCallWalker.descriptor.inputPorts.map(\.name), ["callGraphs", "list"])
        XCTAssertEqual([TestCallWalker.kind, TestClassVerdicts.kind], [55, 56])
    }
}
