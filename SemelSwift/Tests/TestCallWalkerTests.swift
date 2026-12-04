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

    override func setUpWithError() throws {
        try super.setUpWithError()
        try TypeRegistry.register(types: [TestSelection.self])
    }

    private struct Output {
        let verdicts: TestClassVerdicts
        let report: String
        let admitted: TestSelection
    }

    /// The walk of `graphs` with `list` as the project's, or with none.
    private func walk(_ graphs: [SwiftCallGraph], list: String?) throws -> Output {
        let node = try TestCallWalker(thisNode: NodeRecord(id: 1, kind: TestCallWalker.kind))
        var wires: [String: NodeValue] = [:]
        for graph in graphs {
            wires[graph.module] = .value(try graph.toJSON().intern())
        }
        // Every port the node declares is there, an unwired one empty.
        var inputs: [String: [String: NodeValue]] = [TestCallWalker.callGraphs: wires, TestCallWalker.list: [:]]
        if let list {
            inputs[TestCallWalker.list] = ["list": .value(try list.intern())]
        }
        let output = try node.process(input: ProcessInput(inputValues: inputs))
        let verdictsJSON = try XCTUnwrap(output.outputValues[TestCallWalker.verdicts]).expectValue().resolveAsString()
        let report = try XCTUnwrap(output.outputValues[TestCallWalker.report]).expectValue().resolveAsString()
        let admittedJSON = try XCTUnwrap(output.outputValues[TestCallWalker.admitted]).expectValue().resolveAsString()
        return Output(verdicts: try TypeRegistry.decodeAndCast(encodedJSON: verdictsJSON), report: report,
                      admitted: try TypeRegistry.decodeAndCast(encodedJSON: admittedJSON))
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
        let unknown = symbol("s:Pool.connect", "Networking", "Pool.connect()")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("PoolTests")],
            definitions: [method("testConnect", in: "PoolTests", calls: [unknown.usr])],
            externals: [unknown])
        let output = try walk([graph], list: basicList)
        XCTAssertEqual(output.report, """
            KitTests.PoolTests: ambient: testConnect → Pool.connect()

            # In no list, nor the SDK's; each counts as ambient until the project's list classifies it.
            ambient Networking.Pool.connect()  # TODO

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
        let read = symbol("s:Database.read", "GRDB", "Database.read(_:)")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("FileTests")],
            definitions: [method("testFile", in: "FileTests", calls: [read.usr])], externals: [read])
        XCTAssertEqual(try walk([graph], list: "sandboxed GRDB.*").verdicts.classes.first?.verdict, .pure)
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
        let odd = symbol("s:Unreadable", nil, "Unreadable")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("OddTests")],
            definitions: [method("testOdd", in: "OddTests", calls: [odd.usr])], externals: [odd])
        XCTAssertTrue(try walk([graph], list: "").report.contains("ambient usr:s:Unreadable  # TODO"))
    }

    /// A C or Objective-C declaration with no module counts as the SDK's.
    func test_aCDeclarationWithNoModuleIsPureWhenNoLineNamesIt() throws {
        let rand = symbol("c:@F@rand", nil, "rand")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("RandTests")],
            definitions: [method("testRand", in: "RandTests", calls: [rand.usr])], externals: [rand])
        XCTAssertEqual(try walk([graph], list: nil).verdicts.classes.first?.verdict, .pure)
        XCTAssertEqual(try walk([graph], list: "ambient usr:c:@F@rand").verdicts.classes.first?.verdict, .ambient)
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
        XCTAssertEqual(TestCallWalker.descriptor.outputPorts, ["verdicts", "report", "admitted"])
        XCTAssertEqual(TestCallWalker.descriptor.inputPorts.map(\.name), ["callGraphs", "list"])
        XCTAssertEqual([TestCallWalker.kind, TestClassVerdicts.kind], [55, 56])
        XCTAssertEqual(TestCallWalker.implementationVersion, 4)
        guard case .optional = TestCallWalker.descriptor.inputPorts[1] else {
            return XCTFail("the project's list is optional")
        }
    }

    // MARK: - What the runner is told to run

    /// A class whose verdict is pure or clock is admitted, an ambient one is not, and the
    /// selection says how many classes the walk saw.
    func test_admittedHoldsTheClassesWhoseVerdictIsPureOrClock() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("ZPureTests"), testClass("ClockTests"), testClass("AmbientTests")],
            definitions: [method("testPure", in: "ZPureTests", calls: [arrayAppend.usr]),
                          method("testClock", in: "ClockTests", calls: [dateInit.usr]),
                          method("testAmbient", in: "AmbientTests", calls: [uuidInit.usr])],
            externals: [arrayAppend, dateInit, uuidInit])
        let output = try walk([graph], list: basicList)

        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.ambient, .clock, .pure])
        XCTAssertEqual(output.admitted, TestSelection(classes: ["KitTests.ClockTests", "KitTests.ZPureTests"], classesSeen: 3))
        XCTAssertEqual(output.admitted.classes, ["KitTests.ClockTests", "KitTests.ZPureTests"])
    }

    func test_admittedIsEmptyWhenNoClassMayRun() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("AmbientTests")],
            definitions: [method("testAmbient", in: "AmbientTests", calls: [uuidInit.usr])], externals: [uuidInit])
        let output = try walk([graph], list: basicList)

        XCTAssertEqual(output.admitted, TestSelection(classes: [], classesSeen: 1))
    }

    // MARK: - Symbols of the walked modules

    /// A symbol of a module whose graph is walked that no graph defines has no body the
    /// index records, a stored property or a compiler-written initializer: it is neither
    /// classified nor left for the list, while a symbol of any other module still is.
    func test_aSymbolOfAWalkedModuleNoGraphDefinesIsSkipped() throws {
        let storedProperty = symbol("s:Kit.AppLock.timeout", "Kit", "AppLock.timeout")
        let kit = SwiftCallGraph(module: "Kit", types: [], definitions: [], externals: [])
        let tests = SwiftCallGraph(
            module: "KitTests", types: [testClass("SkipTests")],
            definitions: [method("testTimeout", in: "SkipTests", calls: [storedProperty.usr, arrayAppend.usr])],
            externals: [storedProperty, arrayAppend])

        let output = try walk([tests, kit], list: "pure Swift.*")
        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.pure])
        XCTAssertTrue(output.verdicts.unclassified.isEmpty, "\(output.verdicts.unclassified)")
        XCTAssertFalse(output.report.contains("TODO"), output.report)

        let withoutKit = try walk([tests], list: "pure Swift.*")
        XCTAssertEqual(withoutKit.verdicts.classes.map(\.verdict), [.ambient], "Kit is not walked here, so the list decides")
        XCTAssertEqual(withoutKit.verdicts.unclassified, [storedProperty])
    }

    // MARK: - Objective-C methods

    private static let frameworkSetUp = "c:objc(cs)XCTestCase(im)setUp"

    private func objectiveCOverrideGraph(callingFrom usr: String) -> SwiftCallGraph {
        let setUpExternal = symbol(usr, "XCTest", "XCTestCase.setUp()")
        func setUpOverride(_ name: String, calls: [String]) -> Definition {
            Definition(symbol: symbol("s:\(name).setUp", "KitTests", "\(name).setUp()"), container: "c:\(name)",
                       calls: calls, overrides: [usr])
        }
        return SwiftCallGraph(
            module: "KitTests", types: [testClass("FirstTests"), testClass("SecondTests")],
            definitions: [setUpOverride("FirstTests", calls: [usr]),
                          setUpOverride("SecondTests", calls: [dateInit.usr]),
                          method("testFirst", in: "FirstTests", calls: []),
                          method("testSecond", in: "SecondTests", calls: [])],
            externals: [setUpExternal, dateInit])
    }

    /// Each class's `super.setUp()` is a call to the framework's method, and takes no other
    /// class's override: SecondTests reads the clock, FirstTests does not.
    func test_aCallToAFrameworksObjectiveCMethodDoesNotReachTheProjectsOverrides() throws {
        let graph = objectiveCOverrideGraph(callingFrom: Self.frameworkSetUp)
        let output = try walk([graph], list: basicList + "\npure XCTest.*\n")

        XCTAssertEqual(output.verdicts.classes.map(\.testClass), ["KitTests.FirstTests", "KitTests.SecondTests"])
        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.pure, .clock])
        XCTAssertEqual(output.admitted.classes, ["KitTests.FirstTests", "KitTests.SecondTests"])
    }

    /// The same shape through a Swift symbol still fans out: only a USR in the Objective-C
    /// namespace no graph defines is cut.
    func test_aCallToASwiftRequirementStillReachesEveryImplementation() throws {
        let graph = objectiveCOverrideGraph(callingFrom: "s:XCTest.setUp")
        let output = try walk([graph], list: basicList + "\npure XCTest.*\n")

        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.clock, .clock])
    }

    /// An Objective-C method some graph defines is the project's own: a call to it reaches
    /// its overrides.
    func test_aCallToAnObjectiveCMethodAGraphDefinesReachesItsOverrides() throws {
        let base = "c:objc(cs)Legacy(im)run"
        let kit = SwiftCallGraph(
            module: "Kit", types: [],
            definitions: [Definition(symbol: symbol(base, "Kit", "Legacy.run()"), container: nil, calls: [], overrides: []),
                          Definition(symbol: symbol("s:Modern.run", "Kit", "Modern.run()"), container: nil,
                                     calls: [dateInit.usr], overrides: [base])],
            externals: [dateInit])
        let tests = SwiftCallGraph(
            module: "KitTests", types: [testClass("LegacyTests")],
            definitions: [method("testRun", in: "LegacyTests", calls: [base])], externals: [])

        let output = try walk([tests, kit], list: basicList)

        XCTAssertEqual(output.verdicts.classes.first?.verdict, .clock)
        XCTAssertEqual(output.verdicts.classes.first?.path, ["testRun", "Modern.run()", "Date.init()"])
    }

    // MARK: - A list's prefix of a USR, through the walk

    func test_aUSRPrefixLineClassifiesAnObjectiveCClassesMembers() throws {
        let fileExists = symbol("c:objc(cs)NSFileManager(im)fileExistsAtPath:", nil, "NSFileManager.fileExists(atPath:)")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("FilesTests")],
            definitions: [method("testExists", in: "FilesTests", calls: [fileExists.usr])], externals: [fileExists])

        XCTAssertEqual(try walk([graph], list: "ambient usr:c:objc(cs)NSFileManager*").verdicts.classes.first?.verdict, .ambient)
        XCTAssertEqual(try walk([graph], list: "pure usr:c:objc(cs)NSFileManager*").verdicts.classes.first?.verdict, .pure)
    }

    // MARK: - The shipped list, and the SDK under it

    /// A call into a module the SDK provides is pure when no line names it; one into other
    /// code is ambient, and the report asks for a line for it alone.
    func test_aCallIntoTheSDKNoLineNamesIsPureAndOtherCodeIsAmbient() throws {
        let read = symbol("s:Database.read", "GRDB", "Database.read(_:)")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("IDTests"), testClass("StoreTests")],
            definitions: [method("testID", in: "IDTests", calls: [uuidInit.usr, arrayAppend.usr]),
                          method("testStore", in: "StoreTests", calls: [uuidInit.usr, read.usr])],
            externals: [uuidInit, arrayAppend, read], sdkModules: ["Foundation", "Swift"])

        let output = try walk([graph], list: nil)

        XCTAssertEqual(output.verdicts.classes, [
            .init(testClass: "KitTests.IDTests", verdict: .pure, path: []),
            .init(testClass: "KitTests.StoreTests", verdict: .ambient, path: ["testStore", "Database.read(_:)"]),
        ])
        XCTAssertEqual(output.verdicts.unclassified, [read])
        XCTAssertEqual(output.admitted.classes, ["KitTests.IDTests"])
    }

    /// Without a project list, the shipped one decides: the clock is clock, the host is
    /// ambient, the declared environment is pure.
    func test_withoutAProjectListTheShippedOneDecides() throws {
        let hostName = symbol("c:objc(cs)NSProcessInfo(im)hostName", nil, "NSProcessInfo.hostName.getter")
        let environment = symbol("c:objc(cs)NSProcessInfo(im)environment", nil, "NSProcessInfo.environment.getter")
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("ClockTests"), testClass("EnvironmentTests"), testClass("HostTests")],
            definitions: [method("testNow", in: "ClockTests", calls: [dateInit.usr]),
                          method("testEnvironment", in: "EnvironmentTests", calls: [environment.usr]),
                          method("testHost", in: "HostTests", calls: [hostName.usr])],
            externals: [dateInit, environment, hostName], sdkModules: ["Foundation"])

        let output = try walk([graph], list: nil)

        XCTAssertEqual(output.verdicts.classes.map(\.verdict), [.clock, .pure, .ambient])
        XCTAssertEqual(output.verdicts.unclassified, [])
    }

    /// The project's line for a pattern the shipped list has replaces it.
    func test_aProjectLineReplacesTheShippedLineForTheSamePattern() throws {
        let graph = SwiftCallGraph(
            module: "KitTests", types: [testClass("ClockTests")],
            definitions: [method("testNow", in: "ClockTests", calls: [dateInit.usr])],
            externals: [dateInit], sdkModules: ["Foundation"])

        XCTAssertEqual(try walk([graph], list: nil).verdicts.classes.first?.verdict, .clock)
        XCTAssertEqual(try walk([graph], list: "ambient Foundation.Date.init()").verdicts.classes.first?.verdict, .ambient)
    }
}
