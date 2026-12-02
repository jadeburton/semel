//
//  FormulaParserTests.swift
//  semel_tests
//

@testable import SemelCore
import XCTest
import SemelNodeKit

final class FormulaParserTests: SemelCoreTestCase {

    private func parse(_ source: String) throws -> [String: GraphSpecNode] {
        try FormulaFile.parse(source, basePath: Path("."), wildcardExpander: { _ in [] })
    }

    // MARK: - Leaf node construction

    func test_leafNode_typeName() throws {
        let result = try parse("product \"X\" = StaticFile(path: 'src/hello.c').output")
        XCTAssertEqual(result["X"]?.typeName, "StaticFile")
    }

    func test_leafNode_arg() throws {
        let result = try parse("product \"X\" = StaticFile(path: 'src/hello.c').output")
        XCTAssertEqual(result["X"]?.properties, [GraphSpecProperty(key: "path", value: "src/hello.c")])
    }

    func test_leafNode_outputPort() throws {
        let result = try parse("product \"X\" = StaticFile(path: 'src/hello.c').output")
        XCTAssertEqual(result["X"]?.outputPort, "output")
    }

    func test_leafNode_noOutputPort_resolvesToTheTypesSingleOutputPort() throws {
        // A node constructor without an explicit .port is resolved against the registered
        // type: StaticFile declares exactly one output port, so that is what it gets.
        let result = try parse("product \"X\" = StaticFile(path: 'src/hello.c')")
        XCTAssertEqual(result["X"]?.outputPort, "output")
    }

    // Only an unregistered type leaves the placeholder in place — there is nothing
    // downstream that resolves "_default", so this is a formula naming a type that does
    // not exist, not a deferred resolution.
    func test_leafNode_noOutputPort_unknownType_keepsPlaceholder() throws {
        let result = try parse("product \"X\" = NoSuchNodeType(path: 'src/hello.c')")
        XCTAssertEqual(result["X"]?.outputPort, "_default")
    }

    func test_leafNode_multipleArgs() throws {
        let result = try parse("product \"X\" = Tool(name: 'foo', version: '1.0').output")
        let node = try XCTUnwrap(result["X"])
        XCTAssertEqual(node.properties.count, 2)
        XCTAssertEqual(node.properties[0], GraphSpecProperty(key: "name", value: "foo"))
        XCTAssertEqual(node.properties[1], GraphSpecProperty(key: "version", value: "1.0"))
    }

    // MARK: - No-arg node

    func test_noArgNode_typeName() throws {
        let result = try parse("product \"X\" = SettingsLiteral().output")
        XCTAssertEqual(result["X"]?.typeName, "SettingsLiteral")
    }

    func test_noArgNode_emptyArgs() throws {
        let result = try parse("product \"X\" = SettingsLiteral().output")
        XCTAssertEqual(result["X"]?.properties, [])
    }

    func test_noArgNode_outputPort() throws {
        let result = try parse("product \"X\" = SettingsLiteral().output")
        XCTAssertEqual(result["X"]?.outputPort, "output")
    }

    // MARK: - Wire input ports

    func test_wire_portName() throws {
        let result = try parse(
            "product \"X\" = Tool(input: [\"hello.c\": StaticFile(path: 'hello.c').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.portName, "input")
    }

    func test_wire_wireName() throws {
        let result = try parse(
            "product \"X\" = Tool(input: [\"hello.c\": StaticFile(path: 'hello.c').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires.first?.name, "hello.c")
    }

    func test_wire_upstreamNodeTypeName() throws {
        let result = try parse(
            "product \"X\" = Tool(input: [\"hello.c\": StaticFile(path: 'hello.c').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires.first?.node.typeName, "StaticFile")
    }

    func test_wire_upstreamNodeOutputPort() throws {
        let result = try parse(
            "product \"X\" = Tool(input: [\"hello.c\": StaticFile(path: 'hello.c').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires.first?.node.outputPort, "output")
    }

    func test_multipleWires_count() throws {
        let result = try parse(
            "product \"X\" = Linker(input: [\"a.o\": Compiler(path: 'a').output, \"b.o\": Compiler(path: 'b').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires.count, 2)
    }

    func test_multipleWires_firstWireName() throws {
        let result = try parse(
            "product \"X\" = Linker(input: [\"a.o\": Compiler(path: 'a').output, \"b.o\": Compiler(path: 'b').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires[0].name, "a.o")
    }

    func test_multipleWires_secondWireName() throws {
        let result = try parse(
            "product \"X\" = Linker(input: [\"a.o\": Compiler(path: 'a').output, \"b.o\": Compiler(path: 'b').output]).output"
        )
        XCTAssertEqual(result["X"]?.inputs.first?.wires[1].name, "b.o")
    }

    func test_multipleInputPorts_count() throws {
        let result = try parse("""
            product "X" = Tool(
                config: ["c": SettingsLiteral().output],
                input : ["f": StaticFile(path: 'f').output]
            ).output
            """)
        XCTAssertEqual(result["X"]?.inputs.count, 2)
    }

    func test_multipleInputPorts_portNames() throws {
        let result = try parse("""
            product "X" = Tool(
                config: ["c": SettingsLiteral().output],
                input : ["f": StaticFile(path: 'f').output]
            ).output
            """)
        let portNames = result["X"]?.inputs.map(\.portName) ?? []
        XCTAssertTrue(portNames.contains("config"))
        XCTAssertTrue(portNames.contains("input"))
    }

    // MARK: - Zero-param function

    func test_zeroParamFunc_callSite_isInlined() throws {
        let result = try parse("""
            func path() = 'src/hello.c'
            product "X" = StaticFile(path: path()).output
            """)
        XCTAssertEqual(result["X"]?.properties.first?.value, "src/hello.c")
    }

    // MARK: - One-param function, positional call

    func test_oneParamFunc_positional_typeName() throws {
        let result = try parse("""
            func file(path) = StaticFile(path: path).output
            product "X" = file('src/hello.c')
            """)
        XCTAssertEqual(result["X"]?.typeName, "StaticFile")
    }

    func test_oneParamFunc_positional_argValue() throws {
        let result = try parse("""
            func file(path) = StaticFile(path: path).output
            product "X" = file('src/hello.c')
            """)
        XCTAssertEqual(result["X"]?.properties.first?.value, "src/hello.c")
    }

    func test_oneParamFunc_positional_port() throws {
        let result = try parse("""
            func file(path) = StaticFile(path: path).output
            product "X" = file('src/hello.c')
            """)
        XCTAssertEqual(result["X"]?.outputPort, "output")
    }

    // MARK: - One-param function, named call

    func test_oneParamFunc_namedArg_argValue() throws {
        let result = try parse("""
            func file(path) = StaticFile(path: path).output
            product "X" = file(path: 'src/hello.c')
            """)
        XCTAssertEqual(result["X"]?.properties.first?.value, "src/hello.c")
    }

    // MARK: - Two-param function

    func test_twoParamFunc_positionalArgs() throws {
        let result = try parse("""
            func make(name, ext) = Artifact(name: name, ext: ext).output
            product "X" = make('foo', 'o')
            """)
        let node = try XCTUnwrap(result["X"])
        XCTAssertEqual(node.properties.first(where: { $0.key == "name" })?.value, "foo")
        XCTAssertEqual(node.properties.first(where: { $0.key == "ext" })?.value, "o")
    }

    // MARK: - Forward reference

    func test_forwardReference_productBeforeFunc() throws {
        let result = try parse("""
            product "X" = file('src/hello.c')
            func file(path) = StaticFile(path: path).output
            """)
        XCTAssertEqual(result["X"]?.typeName, "StaticFile")
        XCTAssertEqual(result["X"]?.properties.first?.value, "src/hello.c")
    }

    // MARK: - Parameter shadowing

    func test_parameterShadowing_localOverridesGlobal() throws {
        let result = try parse("""
            func path() = 'global/path'
            func file(path) = StaticFile(path: path).output
            product "X" = file('local/path')
            """)
        XCTAssertEqual(result["X"]?.properties.first?.value, "local/path")
    }

    // MARK: - What a func body sees (B-108)

    /// A func may be written by someone other than the formula calling it, so a `%%f%%` in
    /// its body is its own text, not the caller's loop variable.
    func test_aFuncBodyDoesNotSeeTheCallersForEachVariable() throws {
        let result = try parse("""
            func tag() = Tool(name: '%%f%%').output
            product "X" = Linker(input: [{f: 'a', 'b'} "%%f%%": tag()]).output
            """)
        let wires = try XCTUnwrap(result["X"]?.inputs.first?.wires)
        XCTAssertEqual(wires.map(\.name), ["a", "b"])
        XCTAssertEqual(wires.map { $0.node.properties.first?.value }, ["%%f%%", "%%f%%"])
    }

    func test_aFuncBodyDoesNotSeeTheCallersParameters() throws {
        XCTAssertThrowsError(try parse("""
            func inner() = StaticFile(path: path).output
            func outer(path) = inner()
            product "X" = outer('src/a.c')
            """)) { error in
            XCTAssertEqual("\(error)", "Undefined identifier 'path'")
        }
    }

    /// Whether or not the body happens to read it.
    func test_aParameterLeftOutOfACallIsAnError() throws {
        XCTAssertThrowsError(try parse("""
            func file(path, mode) = StaticFile(path: path).output
            product "X" = file(path: 'src/a.c')
            """)) { error in
            XCTAssertEqual("\(error)", "'file' is called without its parameter 'mode'")
        }
    }

    /// The formula names the folder; the func names the pattern.
    func test_aParameterIsATemplateVariableInTheBody() throws {
        var patterns: [String] = []
        let result = try FormulaFile.parse("""
            func objects(sources) = Linker(input: [{file: '%%sources%%/*.c'} "%%file.0%%.o": StaticFile(path: file)]).output
            product "X" = objects(sources: 'input:/hello/src')
            """, basePath: Path("."), wildcardExpander: { pattern in
                patterns.append(pattern)
                return ["input:/hello/src/main.c", "input:/hello/src/util.c"]
            })

        XCTAssertEqual(patterns, ["input:/hello/src/*.c"])
        let wires = try XCTUnwrap(result["X"]?.inputs.first?.wires)
        XCTAssertEqual(wires.map(\.name), ["main.o", "util.o"])
        XCTAssertEqual(wires.first?.node.properties.first?.value, "input:/hello/src/main.c")
    }

    // MARK: - A call made again (B-155)

    /// Whether two nodes hold their inputs in one array's storage: what copies of one value
    /// do, and what two values evaluated apart never do.
    private func shareStorage(_ lhs: GraphSpecNode?, _ rhs: GraphSpecNode?) throws -> Bool {
        let lhs = try XCTUnwrap(lhs)
        let rhs = try XCTUnwrap(rhs)
        return lhs.inputs.withUnsafeBufferPointer { left in
            rhs.inputs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    /// A function called again with the same arguments is the value its first call made,
    /// its storage shared: a generated formula calls one settings function from every
    /// compile, and evaluating each call afresh spelled an app's products out, a gigabyte
    /// of nodes for Sequel Ace.
    func test_aCallMadeAgainWithTheSameArgumentsIsOneValue() throws {
        let result = try parse("""
            func settings(role) = Merger(input: [StaticFile(path: 'semel.config').output, Literal(role: role).output]).output
            product "A" = Tool(configuration: [settings(role: 'compile')]).output
            product "B" = Tool(configuration: [settings(role: 'compile')]).output
            product "C" = Tool(configuration: [settings(role: 'link')]).output
            """)

        let settingsOf = { (product: String) in result[product]?.inputs.first?.wires.first?.node }
        XCTAssertTrue(try shareStorage(settingsOf("A"), settingsOf("B")))
        XCTAssertFalse(try shareStorage(settingsOf("A"), settingsOf("C")))
        XCTAssertNotEqual(settingsOf("A"), settingsOf("C"))
    }

    /// A call's value depends on its arguments' values, not on how the caller spelled them:
    /// a node argument made twice is the same argument.
    func test_aCallWithAnEqualNodeArgumentIsOneValue() throws {
        let result = try parse("""
            func compile(config) = Compiler(configuration: [config], input: [StaticFile(path: 'a.c').output]).output
            product "A" = compile(config: Literal(role: 'compile').output)
            product "B" = compile(config: Literal(role: 'compile').output)
            """)

        XCTAssertTrue(try shareStorage(result["A"], result["B"]))
    }

    // MARK: - For-each except (B-123)

    /// A stand-in for `ProjectBuilder`'s expander over one folder, `input:/lib`: a pattern
    /// yields the files it matches there, as full paths, sorted.
    private func parse(_ source: String, files: [String]) throws -> [String: GraphSpecNode] {
        try FormulaFile.parse(source, basePath: Path("input:/lib"), wildcardExpander: { pattern in
            files.filter { WildcardSegment.matches(pattern: String(pattern.dropFirst("input:/lib/".count)), name: $0) }
                 .map { "input:/lib/\($0)" }
                 .sorted()
        })
    }

    private func wireNames(_ result: [String: GraphSpecNode]) throws -> [String] {
        try XCTUnwrap(result["X"]?.inputs.first?.wires).map(\.name)
    }

    func test_aForEachWithoutExceptIteratesEveryMatch() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <*.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: ["lapi.c", "lua.c", "onelua.c"])
        XCTAssertEqual(try wireNames(result), ["lapi.o", "lua.o", "onelua.o"])
    }

    /// Lua's case: every C file in the folder but the mains, named as the pattern would
    /// have named them — the literal and the match meet as one expanded path.
    func test_exceptRemovesItsItemsFromThePatternsMatches() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <*.c> except <lua.c>, <onelua.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: ["lapi.c", "lcode.c", "lua.c", "onelua.c"])
        XCTAssertEqual(try wireNames(result), ["lapi.o", "lcode.o"])
        XCTAssertEqual(try XCTUnwrap(result["X"]?.inputs.first?.wires.first).node.properties.first?.value,
                       "input:/lib/lapi.c")
    }

    /// The negative pattern enumeration cannot say: a naming convention, not a list.
    func test_exceptTakesAPatternToo() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <*.c> except <test_*.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: ["format.c", "os.c", "test_format.c", "test_os.c"])
        XCTAssertEqual(try wireNames(result), ["format.o", "os.o"])
    }

    /// A stand-in for the builder's expander over a tree under `input:/lib`, matching as it
    /// does: the rest of the pattern against each file's path below the folder.
    private func parse(_ source: String, tree: [String]) throws -> [String: GraphSpecNode] {
        try FormulaFile.parse(source, basePath: Path("input:/lib"), wildcardExpander: { pattern in
            let rest = Path(String(pattern.dropFirst("input:/lib/".count))).segments
            return tree.filter { WildcardPath.matches(pattern: rest, path: Path($0).segments) }
                       .map { "input:/lib/\($0)" }
                       .sorted()
        })
    }

    /// A capture after a `**` reads the file's own name, not the folder the `**` took.
    func test_aCaptureAfterADoubleStarReadsTheFilesName() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <**/*.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, tree: ["a.c", "core/b.c", "core/deep/c.c", "core/deep/c.h"])
        XCTAssertEqual(try wireNames(result), ["a.o", "b.o", "c.o"])
    }

    /// `except` meets `**` as expanded paths: a folder's files by a pattern of its own, one
    /// file by its path.
    func test_exceptRemovesFromADoubleStarsMatches() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <**/*.c> except <tests/**>, <core/main.c>} "%%f%%.o": StaticFile(path: f)])
            """, tree: ["a.c", "core/b.c", "core/main.c", "tests/t.c", "tests/deep/u.c"])
        XCTAssertEqual(try wireNames(result), ["input:/lib/a.c.o", "input:/lib/core/b.c.o"])
    }

    func test_exceptSubtractsFromLiteralItems() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: 'a', 'b', 'c' except 'b'} "%%f%%": StaticFile(path: f)])
            """)
        XCTAssertEqual(try wireNames(result), ["a", "c"])
    }

    /// A project may keep an exclusion after the file is gone upstream.
    func test_anExceptItemThatMatchesNothingIsNotAnError() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <*.c> except <ltests.c>, <gone_*.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: ["lapi.c", "lua.c"])
        XCTAssertEqual(try wireNames(result), ["lapi.o", "lua.o"])
    }

    func test_anExceptThatRemovesEveryItemIsAnError() {
        XCTAssertThrowsError(try parse("""
            product "X" = Linker(input: [{f: <*.c> except <lua.c>, <onelua.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: ["lua.c", "onelua.c"])) { error in
            XCTAssertEqual("\(error)", "for-each '{f: ...}' leaves nothing: its 'except' removes every item it matched "
                                     + "(input:/lib/lua.c, input:/lib/onelua.c)")
        }
    }

    /// The builder's first pass, before the folder's manifest has arrived, expands every
    /// pattern to nothing; that is no wires yet, as it is without `except`.
    func test_aPatternMatchingNothingIsNotAnErrorWithExcept() throws {
        let result = try parse("""
            product "X" = Linker(input: [{f: <*.c> except <lua.c>} "%%f.0%%.o": StaticFile(path: f)])
            """, files: [])
        XCTAssertEqual(try wireNames(result), [])
    }

    func test_exceptIsANameEverywhereElse() throws {
        let result = try parse("""
            func except(path) = StaticFile(path: path)
            func objects(except) = Linker(input: [{f: except} "%%f%%": except(path: f)])
            func others(except) = Linker(input: [{f: 'a', except} "%%f%%": StaticFile(path: f)])
            func keyed(except) = Linker(input: [except: except('e')])
            product "X" = Linker(input: [{except: 'a', 'b' except 'b'} "%%except%%": except('%%except%%')])
            product "Y" = objects(except: 'c')
            product "Z" = others(except: 'd')
            product "W" = keyed(except: 'k')
            """)
        XCTAssertEqual(try wireNames(result), ["a"])
        XCTAssertEqual(result["X"]?.inputs.first?.wires.first?.node.properties.first?.value, "a")
        XCTAssertEqual(result["Y"]?.inputs.first?.wires.map(\.name), ["c"])
        XCTAssertEqual(result["Z"]?.inputs.first?.wires.map(\.name), ["a", "d"])
        XCTAssertEqual(result["W"]?.inputs.first?.wires.map(\.name), ["k"])
        XCTAssertEqual(result["W"]?.inputs.first?.wires.first?.node.properties.first?.value, "e")
    }

    func test_aSecondExceptIsRejected() {
        XCTAssertThrowsError(try parse("""
            product "X" = Linker(input: [{f: 'a', 'b' except 'a' except 'b'} "%%f%%": StaticFile(path: f)])
            """))
    }

    // MARK: - Comments

    func test_lineComment_isIgnored() throws {
        let result = try parse("""
            // This is a comment
            product "X" = StaticFile(path: 'hello').output
            // Another comment
            """)
        XCTAssertNotNil(result["X"])
    }

    func test_inlineComment_isIgnored() throws {
        let result = try parse("""
            func path() = 'hello' // inline comment after body
            product "X" = StaticFile(path: path()).output
            """)
        XCTAssertNotNil(result["X"])
    }

    // MARK: - Multiple products

    func test_multipleProducts_count() throws {
        let result = try parse("""
            product "A" = StaticFile(path: 'a').output
            product "B" = StaticFile(path: 'b').output
            """)
        XCTAssertEqual(result.count, 2)
    }

    func test_multipleProducts_keysPresent() throws {
        let result = try parse("""
            product "A" = StaticFile(path: 'a').output
            product "B" = StaticFile(path: 'b').output
            """)
        XCTAssertNotNil(result["A"])
        XCTAssertNotNil(result["B"])
    }

    func test_multipleProducts_independentValues() throws {
        let result = try parse("""
            product "A" = StaticFile(path: 'a').output
            product "B" = StaticFile(path: 'b').output
            """)
        XCTAssertEqual(result["A"]?.properties.first?.value, "a")
        XCTAssertEqual(result["B"]?.properties.first?.value, "b")
    }

    // MARK: - Double-quoted strings

    func test_doubleQuotedString_inProperty() throws {
        let result = try parse("product \"X\" = StaticFile(path: \"src/hello.c\").output")
        XCTAssertEqual(result["X"]?.properties.first?.value, "src/hello.c")
    }

    func test_singleQuotedProductName() throws {
        // Product names support single-quoted names via the lexer.
        let result = try parse("product 'My.Product' = StaticFile(path: 'hello').output")
        XCTAssertNotNil(result["My.Product"])
    }

    // MARK: - Full spec example

    private let specExample = """
        // code comments allowed

        func path() = 'input:/swift/Package.swift'

        // note: the "path" symbol resolves to the parameter, not the global function.
        func file(path) = StaticFile(path: path).output

        func result(path) = SwiftPackageReader(
          configuration: ['config': SettingsLiteral().output],
          packageFile: ["Package.swift": file(path)]
        ).packageJSON

        product "Package.json" = result(path())
        product "Extra.json" = result(path: 'input:/swift/Extra/Package.swift')
        """

    func test_specExample_packageJson_typeName() throws {
        let result = try parse(specExample)
        XCTAssertEqual(result["Package.json"]?.typeName, "SwiftPackageReader")
    }

    func test_specExample_packageJson_outputPort() throws {
        let result = try parse(specExample)
        XCTAssertEqual(result["Package.json"]?.outputPort, "packageJSON")
    }

    func test_specExample_packageJson_inputPortCount() throws {
        let result = try parse(specExample)
        XCTAssertEqual(result["Package.json"]?.inputs.count, 2)
    }

    func test_specExample_configurationWire_name() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "configuration" }))
        XCTAssertEqual(port.wires.first?.name, "config")
    }

    func test_specExample_configurationWire_upstreamType() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "configuration" }))
        XCTAssertEqual(port.wires.first?.node.typeName, "SettingsLiteral")
    }

    func test_specExample_configurationWire_upstreamPort() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "configuration" }))
        XCTAssertEqual(port.wires.first?.node.outputPort, "output")
    }

    func test_specExample_packageFileWire_name() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "packageFile" }))
        XCTAssertEqual(port.wires.first?.name, "Package.swift")
    }

    func test_specExample_packageFileWire_staticFileType() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "packageFile" }))
        XCTAssertEqual(port.wires.first?.node.typeName, "StaticFile")
    }

    func test_specExample_packageFileWire_pathArg() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Package.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "packageFile" }))
        let staticFile = try XCTUnwrap(port.wires.first?.node)
        XCTAssertEqual(staticFile.properties.first?.value, "input:/swift/Package.swift")
    }

    func test_specExample_extraJson_differentPath() throws {
        let result = try parse(specExample)
        let node = try XCTUnwrap(result["Extra.json"])
        let port = try XCTUnwrap(node.inputs.first(where: { $0.portName == "packageFile" }))
        let staticFile = try XCTUnwrap(port.wires.first?.node)
        XCTAssertEqual(staticFile.properties.first?.value, "input:/swift/Extra/Package.swift")
    }

    func test_specExample_extraJson_sameStructureAsPackageJson() throws {
        let result = try parse(specExample)
        let pkgNode   = try XCTUnwrap(result["Package.json"])
        let extraNode = try XCTUnwrap(result["Extra.json"])
        // Both products should resolve to SwiftPackageReader with the same port layout
        XCTAssertEqual(pkgNode.typeName,   extraNode.typeName)
        XCTAssertEqual(pkgNode.outputPort, extraNode.outputPort)
        XCTAssertEqual(pkgNode.inputs.count, extraNode.inputs.count)
    }

    // MARK: - Error cases

    func test_error_undefinedIdentifier_inNodeProperty() {
        XCTAssertThrowsError(try parse(
            "product \"X\" = StaticFile(path: missing).output"
        ))
    }

    func test_error_undefinedIdentifier_inFunctionBody() {
        XCTAssertThrowsError(try parse("""
            func foo(x) = StaticFile(path: y).output
            product "X" = foo('hello')
            """))
    }

    func test_error_wrongArgumentCount_tooMany() {
        XCTAssertThrowsError(try parse("""
            func noArgs() = 'literal'
            product "X" = noArgs('extra').output
            """))
    }

    func test_error_positionalArgInNodeConstruction() {
        XCTAssertThrowsError(try parse(
            "product \"X\" = StaticFile('hello').output"
        ))
    }

    func test_error_wireSyntaxInFunctionCall() {
        XCTAssertThrowsError(try parse("""
            func foo(x) = StaticFile(path: x).output
            product "X" = foo(x: ["k": StaticFile(path: 'a').output])
            """))
    }

    func test_error_productResolvesToString() {
        XCTAssertThrowsError(try parse("""
            func str() = 'just a string'
            product "X" = str()
            """))
    }

    func test_error_unterminatedString() {
        XCTAssertThrowsError(try parse(
            "product \"X\" = StaticFile(path: 'unterminated)"
        ))
    }

    func test_error_unknownTokenAtTopLevel() {
        XCTAssertThrowsError(try parse(
            "StaticFile(path: 'hello')"
        ))
    }

    // MARK: - include <node>

    /// B-10. `include` names a node whose output is formula text — a Swift package's
    /// generated formula, say — and merges that text in before resolution, so its products
    /// are the formula's products and its funcs are callable from the formula's own
    /// definitions. The language knows nothing about what the node is: the reader is
    /// keyed by the node's rendered spec, which is what the builder wires.
    private let source = "StaticFile(path: 'input:/repo/formula.txt').output"

    private func parse(_ text: String, included: [String: String]) throws -> [String: GraphSpecNode] {
        try FormulaFile.parse(text, basePath: Path("input:/repo"),
                              wildcardExpander: { _ in [] },
                              includeReader: { included[$0.asString(omitOutputPort: false)] })
    }

    func test_anIncludedFormulasProductsBecomeTheFormulasProducts() throws {
        let result = try parse("include \(source)", included: [
            source: "product 'libX.a' = StaticFile(path: 'input:/repo/x').output",
        ])

        XCTAssertEqual(result["libX.a"]?.typeName, "StaticFile")
    }

    func test_theFormulaCanCallTheIncludedFuncsAndAddProducts() throws {
        let result = try parse("""
            include \(source)
            product 'extra' = compilerX()
            """, included: [
            source: """
                func compilerX() = StaticFile(path: 'input:/repo/x').output
                product 'libX.a' = compilerX()
                """,
        ])

        XCTAssertEqual(Set(result.keys), ["libX.a", "extra"])
        XCTAssertEqual(result["extra"]?.typeName, "StaticFile")
    }

    /// The include expression is a full expression: it may call the formula's own funcs
    /// and use path literals, and the reader is asked for the node it resolves to.
    func test_theIncludeExpressionIsResolvedLikeAProductBody() throws {
        var asked: [String] = []
        _ = try FormulaFile.parse("""
            func text(p) = StaticFile(path: p).output
            include text(p: <Sub/formula.txt>)
            """, basePath: Path("input:/repo"),
            wildcardExpander: { _ in [] },
            includeReader: { asked.append($0.asString(omitOutputPort: false)); return nil })

        XCTAssertEqual(asked, ["StaticFile(path: 'input:/repo/Sub/formula.txt').output"])
    }

    /// Until the included text is on the wire nothing can be resolved — the formula's own
    /// products may call the included funcs — so the result is empty and the caller,
    /// having been asked for the node, wires it and returns later.
    func test_anIncludeNotYetAvailableYieldsNoProducts() throws {
        let result = try parse("""
            include \(source)
            product 'extra' = compilerX()
            """, included: [:])

        XCTAssertTrue(result.isEmpty)
    }

    /// An include that cannot be read yet does not stop the ones after it from being asked
    /// for: the caller wires every node the texts name, so none of them is unwired — and
    /// its subgraph collected — while a sibling is on its way or in error (B-125).
    func test_anIncludeNotYetAvailableStillAsksForTheIncludesAfterIt() throws {
        let other = "StaticFile(path: 'input:/repo/other.txt').output"
        let nested = "StaticFile(path: 'input:/repo/nested.txt').output"
        var asked: [String] = []
        let result = try FormulaFile.parse("""
            include \(source)
            include \(other)
            product 'extra' = compilerX()
            """, basePath: Path("input:/repo"),
            wildcardExpander: { _ in [] },
            includeReader: { included in
                let spec = included.asString(omitOutputPort: false)
                asked.append(spec)
                return spec == other ? "include \(nested)\nproduct 'libO.a' = StaticFile(path: 'input:/repo/o').output" : nil
            })

        XCTAssertEqual(asked, [source, other, nested])
        XCTAssertTrue(result.isEmpty)
    }

    /// An included text may include a node over its own funcs — a package's formula, a
    /// listing of the test bundle its funcs build (B-172) — and that text's products may
    /// call its includer's funcs in turn.
    func test_anIncludedTextMayIncludeANodeOverItsOwnFuncs() throws {
        let package = """
            func bundle() = StaticFile(path: 'input:/repo/bundle').output
            func run(testClass) = Runner(testClass: testClass, input: ['bundle': bundle()]).result
            include Lister(input: ['bundle': bundle()]).formula
            """
        var listed: [GraphSpecNode] = []
        let result = try FormulaFile.parse("include \(source)", basePath: Path("input:/repo"),
                                           wildcardExpander: { _ in [] },
                                           includeReader: { included in
                                               guard included.typeName == "Lister" else {
                                                   return package
                                               }
                                               listed.append(included)
                                               return "product 'Kit.result' = run(testClass: 'KitTests')"
                                           })

        let bundle = try XCTUnwrap(listed.first?.inputs.first?.wires.first?.node)
        XCTAssertEqual(bundle.typeName, "StaticFile")
        let run = try XCTUnwrap(result["Kit.result"])
        XCTAssertEqual(run.typeName, "Runner")
        XCTAssertEqual(run.properties.map(\.value), ["KitTests"])
        XCTAssertEqual(run.inputs.first?.wires.first?.node.typeName, "StaticFile")
    }

    /// A sibling's funcs are not callable from an include: what one can call does not
    /// depend on the order the texts are merged in.
    func test_anIncludeCannotCallASiblingTextsFuncs() throws {
        let other = "StaticFile(path: 'input:/repo/other.txt').output"
        let texts = [source: "func bundle() = StaticFile(path: 'input:/repo/bundle').output",
                     other:  "include Lister(input: ['bundle': bundle()]).formula"]
        var asked: [String] = []
        _ = try FormulaFile.parse("include \(source)\ninclude \(other)", basePath: Path("input:/repo"),
                                  wildcardExpander: { _ in [] },
                                  includeReader: { included in
                                      let spec = included.asString(omitOutputPort: false)
                                      asked.append(spec)
                                      return texts[spec]
                                  })

        XCTAssertEqual(asked.count, 3)
        XCTAssertFalse(asked.contains { $0.contains("input:/repo/bundle") }, "asked: \(asked)")
    }

    func test_twoIncludesAreMergedInOrder() throws {
        let other = "StaticFile(path: 'input:/repo/other.txt').output"
        let result = try parse("include \(source)\ninclude \(other)", included: [
            source: "product 'a' = StaticFile(path: 'input:/repo/a').output",
            other:  "product 'b' = StaticFile(path: 'input:/repo/b').output",
        ])

        XCTAssertEqual(Set(result.keys), ["a", "b"])
    }

    /// Two includes that reach the same dependency each carry its generated funcs,
    /// identically. The same definition twice is one definition, not a clash: they resolve
    /// to the same nodes either way.
    func test_anIdenticalDefinitionFromTwoIncludesIsOneDefinition() throws {
        let other  = "StaticFile(path: 'input:/repo/other.txt').output"
        let shared = "func compilerSwiftSoup() = StaticFile(path: 'input:/repo/Dependencies/SwiftSoup/x').output\n"
        let result = try parse("include \(source)\ninclude \(other)", included: [
            source: shared + "product 'a' = compilerSwiftSoup()",
            other:  shared + "product 'b' = compilerSwiftSoup()",
        ])

        XCTAssertEqual(Set(result.keys), ["a", "b"])
    }

    /// A func or product the formula defines under an included name is an error, not a
    /// silent override: the author cannot see the names a generated formula uses.
    func test_aNameDefinedByBothTheFormulaAndAnIncludeIsRejected() {
        XCTAssertThrowsError(try parse("""
            include \(source)
            func compilerX() = StaticFile(path: 'input:/repo/y').output
            """, included: [
            source: "func compilerX() = StaticFile(path: 'input:/repo/x').output",
        ])) { error in
            XCTAssertTrue(String(describing: error).contains("compilerX"), "got \(error)")
        }
    }

    // MARK: - include funcs <node> (B-67)

    /// An app includes a package's formula to link its modules and objects; the package's
    /// archives are not the app's products.
    func test_includeFuncsBringsTheFuncsAndNotTheProducts() throws {
        let result = try parse("""
            include funcs \(source)
            product 'app' = compilerX()
            """, included: [
            source: """
                func compilerX() = StaticFile(path: 'input:/repo/x').output
                product 'libX.a' = compilerX()
                """,
        ])

        XCTAssertEqual(Set(result.keys), ["app"])
        XCTAssertEqual(result["app"]?.typeName, "StaticFile")
    }

    /// A project's generated formula includes each package's, so what a funcs-only include
    /// reaches through its own includes brings no products either.
    func test_includeFuncsHoldsThroughTheIncludedTextsOwnIncludes() throws {
        let package = "StaticFile(path: 'input:/repo/package.txt').output"
        let result = try parse("include funcs \(source)", included: [
            source:  "include \(package)\nproduct 'project' = StaticFile(path: 'input:/repo/p').output",
            package: "product 'libP.a' = StaticFile(path: 'input:/repo/l').output",
        ])

        XCTAssertTrue(result.isEmpty, "got \(result.keys.sorted())")
    }

    /// One path asking for a text's products is enough, whichever include comes first.
    func test_aTextIncludedBothWaysBringsItsProducts() throws {
        let texts = [source: "product 'libX.a' = StaticFile(path: 'input:/repo/x').output"]

        XCTAssertEqual(Set(try parse("include funcs \(source)\ninclude \(source)", included: texts).keys), ["libX.a"])
        XCTAssertEqual(Set(try parse("include \(source)\ninclude funcs \(source)", included: texts).keys), ["libX.a"])
    }

    /// `funcs` modifies an include only when an expression follows it; a formula's own func
    /// of that name is still called.
    func test_aFuncNamedFuncsIsStillCallableInAnInclude() throws {
        var asked: [String] = []
        _ = try FormulaFile.parse("""
            func funcs(p) = StaticFile(path: p).output
            include funcs(p: <Sub/formula.txt>)
            """, basePath: Path("input:/repo"),
            wildcardExpander: { _ in [] },
            includeReader: { asked.append($0.asString(omitOutputPort: false)); return nil })

        XCTAssertEqual(asked, ["StaticFile(path: 'input:/repo/Sub/formula.txt').output"])
    }

    func test_includeFuncsTakesAPrelude() throws {
        var asked: [String] = []
        _ = try FormulaFile.parse("include funcs 'clang'", basePath: Path("input:/repo"),
                                  wildcardExpander: { _ in [] },
                                  includeReader: { asked.append($0.asString(omitOutputPort: false)); return nil })

        XCTAssertEqual(asked, [clangPrelude])
    }

    // MARK: - Preludes (B-108)

    private let clangPrelude = "FormulaPrelude(name: 'clang').formula"

    /// A string names a plugin's prelude, which the builder wires as a node like any other
    /// included text.
    func test_aStringIncludeNamesTheFormulaPreludeNodeForThatName() throws {
        var asked: [String] = []
        _ = try FormulaFile.parse("include 'clang'", basePath: Path("input:/repo"),
                                  wildcardExpander: { _ in [] },
                                  includeReader: { asked.append($0.asString(omitOutputPort: false)); return nil })

        XCTAssertEqual(asked, [clangPrelude])
    }

    /// The prelude calls its sibling as `objects(…)`, as a formula would; merged, both are
    /// under the namespace.
    func test_aPreludesFuncsAreCalledThroughItsNamespace() throws {
        let result = try parse("""
            include 'clang'
            product 'hello' = clang.executable(sources: <src>)
            """, included: [
            clangPrelude: """
                namespace clang
                func objects(sources) = Compiler(path: sources).output
                func executable(sources) = Linker(input: ['objects': objects(sources: sources)]).output
                """,
        ])

        let hello = try XCTUnwrap(result["hello"])
        XCTAssertEqual(hello.typeName, "Linker")
        XCTAssertEqual(hello.inputs.first?.wires.first?.node.typeName, "Compiler")
        XCTAssertEqual(hello.inputs.first?.wires.first?.node.properties.first?.value, "input:/repo/src")
    }

    /// A namespace keeps the formula's own names free.
    func test_aFormulaFuncMayShareABareNameWithAPreludeFunc() throws {
        let result = try parse("""
            include 'clang'
            func executable() = Mine().output
            product 'theirs' = clang.executable()
            product 'mine' = executable()
            """, included: [
            clangPrelude: "namespace clang\nfunc executable() = Theirs().output",
        ])

        XCTAssertEqual(result["theirs"]?.typeName, "Theirs")
        XCTAssertEqual(result["mine"]?.typeName, "Mine")
    }

    // MARK: Preludes including preludes (B-111)

    private let applePrelude = "FormulaPrelude(name: 'apple').formula"
    private let swiftPrelude = "FormulaPrelude(name: 'swift').formula"

    /// `apple` includes `swift` for its own use, and `swift` stands alone.
    private var nestedPreludes: [String: String] {
        [
            applePrelude: """
                namespace apple
                include 'swift'
                func app(sources) = Bundle(input: ['exe': swift.module(sources: sources)]).output
                """,
            swiftPrelude: "namespace swift\nfunc module(sources) = Compiler(path: sources).output",
        ]
    }

    /// A formula that includes only `apple` has not asked for `swift`; a call into it says
    /// which include is missing rather than resolving through the prelude's own include.
    func test_aPreludeIncludedByAnotherIsNotCallableFromTheFormula() {
        XCTAssertThrowsError(try parse("""
            include 'apple'
            product 'x' = swift.module(sources: <src>)
            """, included: nestedPreludes)) { error in
            XCTAssertEqual("\(error)", "'swift.module' calls into the prelude 'swift', which this formula does not include; "
                                     + "add the include that provides it")
        }
    }

    /// The prelude that includes it may call it, and the formula reaches the result through
    /// the prelude it did include.
    func test_aPreludeMayCallThePreludeItIncludes() throws {
        let result = try parse("include 'apple'\nproduct 'x' = apple.app(sources: <src>)", included: nestedPreludes)

        let product = try XCTUnwrap(result["x"])
        XCTAssertEqual(product.typeName, "Bundle")
        XCTAssertEqual(product.inputs.first?.wires.first?.node.typeName, "Compiler")
    }

    /// Including both is what makes both callable — `HelloApp`'s shape. `swift` first, so
    /// that `apple`'s own include of it finds the text merged already and still counts.
    func test_aFormulaIncludingBothPreludesMayCallBoth() throws {
        let result = try parse("""
            include 'swift'
            include 'apple'
            product 'lib' = swift.module(sources: <lib>)
            product 'x' = apple.app(sources: <src>)
            """, included: nestedPreludes)

        XCTAssertEqual(result["lib"]?.typeName, "Compiler")
        XCTAssertEqual(result["x"]?.typeName, "Bundle")
    }

    /// A prelude reaching for a prelude it does not include is the plugin's bug, and named
    /// as the prelude's — even when the formula happens to include the other one.
    func test_aPreludeCallingAPreludeItDoesNotIncludeIsRejected() {
        var preludes = nestedPreludes
        preludes[applePrelude] = "namespace apple\nfunc app(sources) = Bundle(input: ['exe': swift.module(sources: sources)]).output"

        XCTAssertThrowsError(try parse("""
            include 'apple'
            include 'swift'
            product 'x' = apple.app(sources: <src>)
            """, included: preludes)) { error in
            XCTAssertEqual("\(error)", "the prelude 'apple' calls 'swift.module' without including the prelude that provides 'swift'")
        }
    }

    /// A product in a prelude would be published in every project that includes it.
    func test_aPreludeDeclaringAProductIsRejected() {
        XCTAssertThrowsError(try parse("include 'clang'", included: [
            clangPrelude: "namespace clang\nproduct 'surprise' = StaticFile(path: 'input:/x').output",
        ])) { error in
            XCTAssertEqual("\(error)", "the prelude 'clang' declares the product 'surprise'; a prelude holds funcs only")
        }
    }

    func test_aFormulaCannotDeclareANamespace() {
        XCTAssertThrowsError(try parse("namespace clang\nfunc executable() = Theirs().output", included: [:])) { error in
            XCTAssertEqual("\(error)", "'namespace clang' belongs to a plugin's prelude, not to a formula")
        }
    }
}
