//
//  ProjectBuilderTests.swift
//  semel_tests
//
//  Where a project's products land in the output file system. The rule is not obvious
//  because the two ProjectFinder plugins wire their projectFile port differently: a
//  Swift package is keyed by its *folder*, a .fmla project by the *file*.
//

@testable import SemelCore
import XCTest
import SemelNodeKit

final class ProjectBuilderTests: SemelCoreTestCase {

    /// A builder reads its own `products` port to report what appeared or disappeared, so
    /// processing one needs a graph database holding the builder and its ports, and
    /// nothing else. Without this the class only passed after another suite had left a
    /// database behind.
    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = try DatabaseLayer()
    }

    // MARK: - Helpers

    /// A builder as `createNode` leaves one: a row, and a row for every port its type
    /// declares. The builder reads its own `products` port, and a node missing that row is
    /// a damaged graph rather than a fresh one.
    private func makeBuilderNode(properties: [String: String]) throws -> NodeRecord {
        var node = NodeRecord(parentNodeID: nil, kind: ProjectBuilder.kind, name: nil,
                              properties: properties, scheduled: false, identity: nil)
        node.id = try DatabaseLayer.shared.node.insert(node)
        try node.writePendingToAllOutputsOfNode()
        return node
    }

    /// One product, wired to a node that needs nothing — the product's shape is
    /// irrelevant here, only the output path it is wrapped in.
    private let oneProduct = """
        product 'MyProduct' =
            SettingsLiteral(moduleName: 'X').output
        """

    private func productPaths(projectFile: String,
                              properties: [String: String] = [:],
                              formula: String? = nil) throws -> [String] {
        let builder = try ProjectBuilder(thisNode: try makeBuilderNode(properties: properties))
        let input = ProcessInput(inputValues: [
            ProjectBuilder.projectFileInputPort:  [projectFile: .value(try (formula ?? oneProduct).intern())],
            ProjectBuilder.productInputPort:      [:],
            ProjectBuilder.folderTreesInputPort:  [:],
            ProjectBuilder.graphImportsInputPort: [:],
        ])
        let output = try builder.process(input: input)
        return try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]).keys.sorted()
    }

    // MARK: - Product placement

    /// SwiftPackagePlugin keys the projectFile wire by the package *folder*, so deriving
    /// the output location from the wire key's parent put products one level too high:
    /// the root package's `semel` product landed on `output:/swift/semel`,
    /// the very folder holding the nested packages' products.
    func test_placesAPackageProductInsideThePackageFolder() throws {
        let paths = try productPaths(projectFile: "input:/swift/semel",
                                     properties: ["outputFolder": "input:/swift/semel"])

        XCTAssertEqual(paths, ["output:/swift/semel/MyProduct"])
    }

    /// FormulaFilePlugin keys the wire by the .fmla file itself, whose containing folder
    /// is the project's own directory — so this placement is unchanged.
    func test_placesAFormulaFileProductBesideTheFormulaFile() throws {
        let paths = try productPaths(projectFile: "input:/proj/build.fmla",
                                     properties: ["outputFolder": "input:/proj"])

        XCTAssertEqual(paths, ["output:/proj/MyProduct"])
    }

    /// A node created before the property existed must keep working rather than write its
    /// products to the file-system root.
    func test_fallsBackToTheProjectFilesFolderWhenNoOutputFolderIsSet() throws {
        let paths = try productPaths(projectFile: "input:/proj/build.fmla")

        XCTAssertEqual(paths, ["output:/proj/MyProduct"])
    }

    /// Two packages nested one inside the other are the case that collided. Their
    /// products must land on distinct paths, and neither may be a prefix of the other.
    func test_nestedPackagesProduceNonCollidingProductPaths() throws {
        let outer = try productPaths(projectFile: "input:/repo",
                                     properties: ["outputFolder": "input:/repo"],
                                     formula: "product 'repo' =\n    SettingsLiteral(moduleName: 'X').output")
        let inner = try productPaths(projectFile: "input:/repo/Core",
                                     properties: ["outputFolder": "input:/repo/Core"],
                                     formula: "product 'Core' =\n    SettingsLiteral(moduleName: 'X').output")

        XCTAssertEqual(outer, ["output:/repo/repo"])
        XCTAssertEqual(inner, ["output:/repo/Core/Core"])
        XCTAssertFalse(inner[0].hasPrefix(outer[0] + "/"),
                       "the outer product must not be a folder on the inner product's path")
    }

    // MARK: - A formula that includes another (B-10)

    /// The included node here is a SettingsLiteral, so the spec parses without a real
    /// converter; in a Swift build it is `SwiftFormulaConverter(path: <.>).formula`.
    private let includedNode = "SettingsLiteral(role: 'generated').output"

    private func process(formula: String,
                         includes: [String: NodeValue] = [:]) throws -> ProcessOutput {
        let node = try makeBuilderNode(properties: ["outputFolder": "input:/repo"])
        return try ProjectBuilder(thisNode: node).process(input: ProcessInput(inputValues: [
            ProjectBuilder.projectFileInputPort:  ["input:/repo/semel.fmla": .value(try formula.intern())],
            ProjectBuilder.productInputPort:      [:],
            ProjectBuilder.folderTreesInputPort:  [:],
            ProjectBuilder.graphImportsInputPort: [:],
            ProjectBuilder.includesInputPort:     includes,
        ]))
    }

    /// First pass: the included text is not on the wire yet, so the builder wires the node
    /// the include names — keyed by its own spec — and publishes nothing.
    func test_wiresTheIncludedNodeBeforePublishingAnything() throws {
        let output = try process(formula: "include \(includedNode)")

        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.includesInputPort]?.rendered, [includedNode: includedNode])
        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.productInputPort], [:])
    }

    /// Later pass: the text has arrived, and the included products are published beside
    /// the formula file — the formula's folder, not somewhere the included node chose.
    func test_publishesTheIncludedProductsBesideTheFormula() throws {
        let included = "product 'libX.a' = SettingsLiteral(moduleName: 'X').output"

        let output = try process(formula: "include \(includedNode)",
                                 includes: [includedNode: .value(try included.intern())])

        XCTAssertEqual(try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]).keys.sorted(),
                       ["output:/repo/libX.a"])
    }

    /// An included text may include in turn — a project's generated formula includes each
    /// package's. The nested include is wired once the outer text has arrived, and the
    /// nested text's funcs are callable from the outer text once both are there.
    func test_followsAnIncludeInsideAnIncludedText() throws {
        let innerNode = "SettingsLiteral(role: 'package').output"
        let outer = "include \(innerNode)\nproduct 'App' = kit().output"
        let inner = "func kit() = SettingsLiteral(moduleName: 'Kit')"

        let firstPass = try process(formula: "include \(includedNode)",
                                    includes: [includedNode: .value(try outer.intern())])
        XCTAssertEqual(firstPass.inputWireSpecs[ProjectBuilder.includesInputPort]?.keys.sorted(),
                       [innerNode, includedNode].sorted(), "the nested include is wired")
        XCTAssertEqual(firstPass.inputWireSpecs[ProjectBuilder.productInputPort], [:])

        let secondPass = try process(formula: "include \(includedNode)",
                                     includes: [includedNode: .value(try outer.intern()),
                                                innerNode: .value(try inner.intern())])
        XCTAssertEqual(try XCTUnwrap(secondPass.inputWireSpecs[ProjectBuilder.productInputPort]).keys.sorted(),
                       ["output:/repo/App"])
    }

    /// A pending value on the wire — the node is still waiting on its own inputs — is the
    /// same as no value: nothing is published, and the wire is kept.
    func test_aPendingIncludePublishesNothingYet() throws {
        let output = try process(formula: "include \(includedNode)",
                                 includes: [includedNode: .noValue(reason: .pending)])

        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.productInputPort], [:])
        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.includesInputPort]?.rendered, [includedNode: includedNode])
    }

    // MARK: - projectRoot stamping (B-49)

    /// Every node a product is built through learns the project's root, so its cache key
    /// can name its inputs relative to it. A `StaticFile` is not built through: it is
    /// the pushed file itself, shared by every project that reads it, and stamping it
    /// would split it into one node per project.
    func test_stampsTheProjectRootOnEveryCacheableNodeOfAProduct() throws {
        let output = try process(formula:
            "product 'x' = SampleTool(configuration: ['c': StaticFile(path: 'input:/repo/c').output]).output")

        let spec = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]?["output:/repo/x"]).asString(omitOutputPort: false)
        XCTAssertTrue(spec.contains("SampleTool(projectRoot: 'input:/repo', configuration: ["), spec)
        XCTAssertTrue(spec.contains("StaticFile(path: 'input:/repo/c')"), spec)
        XCTAssertFalse(spec.contains("StaticFile(path: 'input:/repo/c', projectRoot"), spec)
        XCTAssertTrue(spec.contains("OutputFile(path: 'output:/repo/x', input: ["), spec)
    }

    // MARK: - The formula's folder, filled in (B-143)

    /// A node that reads something from beside the formula naming it, as
    /// `SwiftFormulaConverter` reads `semel.config` from its `root`.
    private struct FormulaFolderReader: Node {
        static let kind: UInt = 987_121

        static let descriptor = NodeDescriptor(inputPorts: [.dynamic("files")], outputPorts: ["formula"],
                                               formulaFolderProperty: "root")

        var thisNode: NodeRecord

        init(thisNode: NodeRecord) throws {
            self.thisNode = thisNode
        }

        func process(input: ProcessInput) throws -> ProcessOutput {
            ProcessOutput(outputValues: [:], inputWireSpecs: [:])
        }
    }

    /// The `root` of the one `FormulaFolderReader` among the included nodes.
    private func includedRoots(of output: ProcessOutput) throws -> [String?] {
        try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.includesInputPort]).values
            .filter { $0.typeName == "FormulaFolderReader" }
            .map { spec in spec.properties.first { $0.key == "root" }?.value }
    }

    /// A formula naming a vendored package by its path, with no `root`, gives the node the
    /// formula's own folder there, never the package's.
    func test_anIncludedNodeIsGivenTheFormulasFolderWhereTheFormulaLeavesItOut() throws {
        try TypeRegistry.register(types: [FormulaFolderReader.self])

        let output = try process(formula: "include FormulaFolderReader(path: <Dependencies/X>).formula")

        XCTAssertEqual(try includedRoots(of: output), ["input:/repo"])
    }

    /// A `root` the formula gives is the formula's, and stands.
    func test_aFolderTheFormulaGivesIsKept() throws {
        try TypeRegistry.register(types: [FormulaFolderReader.self])

        let output = try process(formula: "include FormulaFolderReader(path: <Dependencies/X>, root: <Dependencies>).formula")

        XCTAssertEqual(try includedRoots(of: output), ["input:/repo/Dependencies"])
    }

    /// Inside a product the node is filled where it sits, at any depth; a type that declares
    /// no such property is left as the formula wrote it.
    func test_aNodeInsideAProductIsGivenTheFormulasFolder() throws {
        try TypeRegistry.register(types: [FormulaFolderReader.self])

        let output = try process(formula:
            "product 'x' = SampleTool(configuration: ['c': FormulaFolderReader(path: <a>).formula]).output")

        let spec = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]?["output:/repo/x"]).asString(omitOutputPort: false)
        XCTAssertTrue(spec.contains("FormulaFolderReader(path: 'input:/repo/a', root: 'input:/repo')"), spec)
        XCTAssertEqual(spec.components(separatedBy: "root: ").count, 2, "one node is given a root: \(spec)")
    }

    // MARK: - Nested source folders (B-108, B-135)

    private func entries(files: [String] = [], folders: [String] = []) -> [FolderManifestEntry] {
        files.map { FolderManifestEntry(name: $0, isFolder: false, isPinned: true) }
            + folders.map { FolderManifestEntry(name: $0, isFolder: true, isPinned: true) }
    }

    private func process(formula: String, folderTrees: [String: NodeValue]) throws -> ProcessOutput {
        let node = try makeBuilderNode(properties: ["outputFolder": "input:/repo"])
        return try ProjectBuilder(thisNode: node).process(input: ProcessInput(inputValues: [
            ProjectBuilder.projectFileInputPort:  ["input:/repo/semel.fmla": .value(try formula.intern())],
            ProjectBuilder.productInputPort:      [:],
            ProjectBuilder.folderTreesInputPort:  folderTrees,
            ProjectBuilder.graphImportsInputPort: [:],
            ProjectBuilder.includesInputPort:     [:],
        ]))
    }

    /// The paths a product's for-each reached, read back from the `StaticFile`s it wired.
    private func sourcePaths(_ output: ProcessOutput) throws -> [String] {
        let spec = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]?["output:/repo/x"])
        return (spec.inputs.first?.wires.first?.node.inputs.first?.wires ?? []).map(\.name)
    }

    private let recursiveFormula = """
        product 'x' = SampleTool(configuration: [{f: <src/**/*.c>} "%%f%%": StaticFile(path: f).output]).output
        """

    /// The tree the builder reads, as each folder's subtree manifest — a pattern is answered
    /// from the tree of the folder it names before its first wildcard, which for an
    /// `except <src/lib/deep/**>` is `src/lib/deep`: `src` holds a file and two folders, one
    /// of them hidden; `src/lib` holds a file and a folder, which holds one more.
    private func sourceTree() throws -> [String: NodeValue] {
        let listings = [
            "input:/repo/src":          entries(files: ["main.c", "notes.txt"], folders: ["lib", ".cache"]),
            "input:/repo/src/lib":      entries(files: ["util.c", ".hidden.c"], folders: ["deep"]),
            "input:/repo/src/lib/deep": entries(files: ["core.c"]),
            "input:/repo/src/.cache":   entries(files: ["cached.c"]),
        ]
        var trees: [String: NodeValue] = [:]
        for folder in listings.keys {
            trees[folder] = .value(try FolderSubtreeManifest.folding(at: folder, listings: listings).toJSON().intern())
        }
        return trees
    }

    /// One demand and one pass, however deep the tree: the first pass asks for `src`'s tree
    /// and publishes nothing, so a product never links a partial file set; the pass that
    /// has the tree publishes every source in it, two folders down included (B-135).
    func test_aDoubleStarPatternExpandsOnThePassItsFoldersTreeArrives() throws {
        let first = try process(formula: recursiveFormula, folderTrees: [:])
        XCTAssertEqual(first.inputWireSpecs[ProjectBuilder.folderTreesInputPort]?.rendered,
                       ["input:/repo/src": "Folder(path: 'input:/repo/src').subtreeManifest"])
        XCTAssertEqual(first.inputWireSpecs[ProjectBuilder.productInputPort], [:])

        let second = try process(formula: recursiveFormula, folderTrees: try sourceTree())
        XCTAssertEqual(second.inputWireSpecs[ProjectBuilder.folderTreesInputPort]?.keys.sorted(), ["input:/repo/src"],
                       "the tree answers for every folder below, so nothing else is asked for")
        XCTAssertEqual(try sourcePaths(second).count, 3)
    }

    /// Every `.c` at any depth, `src` itself included, sorted, and no hidden file or
    /// anything in a hidden folder.
    func test_aDoubleStarPatternExpandsOverTheWholeTree() throws {
        let output = try process(formula: recursiveFormula, folderTrees: try sourceTree())

        XCTAssertEqual(try sourcePaths(output),
                       ["input:/repo/src/lib/deep/core.c", "input:/repo/src/lib/util.c", "input:/repo/src/main.c"])
    }

    /// `*` stays one level: the same tree under `src/*.c` is `src`'s own `.c` files.
    func test_aSingleStarPatternReadsOneFolder() throws {
        let output = try process(formula: recursiveFormula.replacingOccurrences(of: "src/**/*.c", with: "src/*.c"),
                                 folderTrees: try sourceTree())

        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.folderTreesInputPort]?.keys.sorted(), ["input:/repo/src"])
        XCTAssertEqual(try sourcePaths(output), ["input:/repo/src/main.c"])
    }

    /// A trailing `**` is every file below, whatever its name.
    func test_aTrailingDoubleStarIsEveryFileBelow() throws {
        let output = try process(formula: recursiveFormula.replacingOccurrences(of: "src/**/*.c", with: "src/**"),
                                 folderTrees: try sourceTree())

        XCTAssertEqual(try sourcePaths(output),
                       ["input:/repo/src/lib/deep/core.c", "input:/repo/src/lib/util.c",
                        "input:/repo/src/main.c", "input:/repo/src/notes.txt"])
    }

    /// `except` goes through the same expander, tree included: a subfolder left out by a
    /// pattern of its own.
    func test_exceptWithADoubleStarLeavesOutASubfolder() throws {
        let output = try process(formula: recursiveFormula.replacingOccurrences(of: "<src/**/*.c>",
                                                                                with: "<src/**/*.c> except <src/lib/deep/**>"),
                                 folderTrees: try sourceTree())

        XCTAssertEqual(try sourcePaths(output), ["input:/repo/src/lib/util.c", "input:/repo/src/main.c"])
    }

    /// Before the tree has arrived a pattern matches nothing, and an `except` then removes
    /// everything it has (B-55). That is not yet the error it would be once the tree is
    /// in: the pass asks for the tree and publishes nothing.
    func test_anExceptBeforeTheTreeHasArrivedAsksForItInsteadOfFailing() throws {
        let formula = recursiveFormula.replacingOccurrences(of: "<src/**/*.c>", with: "<src/**/*.c> except <src/main.c>")

        let before = try process(formula: formula, folderTrees: [:])
        XCTAssertEqual(before.inputWireSpecs[ProjectBuilder.folderTreesInputPort]?.keys.sorted(), ["input:/repo/src"])
        XCTAssertEqual(before.inputWireSpecs[ProjectBuilder.productInputPort], [:])

        let whole = try process(formula: formula, folderTrees: try sourceTree())
        XCTAssertEqual(try sourcePaths(whole), ["input:/repo/src/lib/deep/core.c", "input:/repo/src/lib/util.c"])
    }

    /// Once the tree has arrived, an `except` that removes everything is the formula's error.
    func test_anExceptThatEmptiesAWholeTreeIsStillAnError() throws {
        let formula = recursiveFormula.replacingOccurrences(of: "<src/**/*.c>", with: "<src/**/*.c> except <src/**>")

        XCTAssertThrowsError(try process(formula: formula, folderTrees: try sourceTree()))
    }

    // MARK: - Tree products (B-63)

    /// The tree-valued node here is a TreeMerger, so the spec parses without a real
    /// resource compiler; in an app build it is `AssetCatalogCompiler(...).files`.
    private let treeNode = "TreeMerger(under: 'catalog').files"

    /// `treeNode` as it is wired and embedded downstream: TreeMerger has a static input
    /// port, so it is cacheable and carries the project's root.
    private let stampedTreeNode = "TreeMerger(projectRoot: 'input:/repo', under: 'catalog').files"

    private func process(formula: String, trees: [String: NodeValue]) throws -> ProcessOutput {
        let node = try makeBuilderNode(properties: ["outputFolder": "input:/repo"])
        return try ProjectBuilder(thisNode: node).process(input: ProcessInput(inputValues: [
            ProjectBuilder.projectFileInputPort:  ["input:/repo/semel.fmla": .value(try formula.intern())],
            ProjectBuilder.productInputPort:      [:],
            ProjectBuilder.folderTreesInputPort:  [:],
            ProjectBuilder.treesInputPort:        trees,
            ProjectBuilder.graphImportsInputPort: [:],
            ProjectBuilder.includesInputPort:     [:],
        ]))
    }

    private func tree(_ paths: [String]) throws -> NodeValue {
        let entries = try paths.map { TreeManifestEntry(path: $0, hash: try $0.intern(), mode: 0o644) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    /// First pass: the tree's files are decided by the node that makes them, so the
    /// builder wires the expression — keyed by the product folder — and publishes nothing
    /// for it yet, as it does for a wildcard before the folder manifest arrives.
    func test_aTreeProductWiresItsTreeBeforePublishingAnything() throws {
        let output = try process(formula: "product 'Hello.app/' = \(treeNode)", trees: [:])

        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.treesInputPort]?.rendered, ["output:/repo/Hello.app": stampedTreeNode])
        XCTAssertEqual(output.inputWireSpecs[ProjectBuilder.productInputPort], [:])
    }

    /// Later pass: every entry of the tree is a product under the folder, each an
    /// `OutputFile` wrapping a `TreeFile` that picks the entry out of the same tree.
    func test_aTreeProductPublishesOneOutputFilePerEntry() throws {
        let output = try process(formula: "product 'Hello.app/' = \(treeNode)",
                                 trees: ["output:/repo/Hello.app": try tree(["Assets.car", "en.lproj/Localizable.strings"])])

        let products = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort])
        XCTAssertEqual(products.keys.sorted(),
                       ["output:/repo/Hello.app/Assets.car", "output:/repo/Hello.app/en.lproj/Localizable.strings"])
        let spec = try XCTUnwrap(products["output:/repo/Hello.app/en.lproj/Localizable.strings"]).asString(omitOutputPort: false)
        XCTAssertTrue(spec.contains("TreeFile(name: 'en.lproj/Localizable.strings'"), spec)
        XCTAssertTrue(spec.contains(stampedTreeNode), spec)
        XCTAssertTrue(spec.contains("fileMetadata"), "the entry's mode reaches the output file: \(spec)")
    }

    /// An entry's spec is the one the whole walk over it gives — the formula's folder and the
    /// project's root on every node that takes them — though only the entry's own nodes are
    /// walked: the tree's expression, filled once, is shared by every entry, where a bundle
    /// of thousands of files once copied it for each (B-155).
    func test_aTreeEntrysSpecIsTheOneTheWholeWalkGives() throws {
        let nested = "TreeMerger(under: 'outer', input: ['inner': \(treeNode)]).files"
        let output = try process(formula: "product 'Hello.app/' = \(nested)",
                                 trees: ["output:/repo/Hello.app": try tree(["Assets.car"])])

        let published = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]?["output:/repo/Hello.app/Assets.car"])
        let treeSpec = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.treesInputPort]?["output:/repo/Hello.app"])
        let entryShape = GraphSpecNode(TreeFile.self, properties: [TreeFile.nameProperty: "Assets.car"],
                                       inputs: [TreeFile.treeInputPort: ["tree": treeSpec]]).port(TreeFile.outputPort)
        let walked = ProjectBuilder.fillingFormulaFolder("input:/repo", in: entryShape)
            .adding(property: ProjectBuilder.projectRootProperty, value: "input:/repo", where: ProjectBuilder.isCacheable)
        let expected = GraphSpecNode(OutputFile.self, properties: [OutputFile.pathProperty: "output:/repo/Hello.app/Assets.car"],
                                     inputs: [OutputFile.inputPort: ["product": walked]])
            .wiringFileMetadata().port(OutputFile.statusOutputPort)
        XCTAssertEqual(published.asString(omitOutputPort: false), expected.asString(omitOutputPort: false))
        XCTAssertTrue(published.asString(omitOutputPort: false).contains("TreeFile(name: 'Assets.car', projectRoot: 'input:/repo'"),
                      published.asString(omitOutputPort: false))
    }

    /// A subexpression the formula reaches twice — an argument a function wires to two
    /// ports, an expression two products call — is filled once, and every product that
    /// reaches it shares the filled copy: a bundle's expression holds every compile of the
    /// app, and filling each occurrence apart once took the server past six gigabytes
    /// (B-155).
    func test_aSubexpressionReachedTwiceIsFilledIntoOneSharedCopy() throws {
        let output = try process(formula: """
            func pair(inner) = TreeMerger(under: 'pair', input: ['left': inner, 'right': inner]).files
            func leafy() = TreeMerger(under: 'inner', input: ['leaf': \(treeNode)]).files
            product 'a' = pair(inner: leafy())
            product 'b' = pair(inner: leafy())
            """, trees: [:])

        let products = try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort])
        let first    = try wrapped(try XCTUnwrap(products["output:/repo/a"]))
        let second   = try wrapped(try XCTUnwrap(products["output:/repo/b"]))
        let left     = try source("left", of: first)
        XCTAssertTrue(shareStorage(left, try source("right", of: first)))
        XCTAssertTrue(shareStorage(left, try source("left", of: second)))
        XCTAssertEqual(left.asString(omitOutputPort: false),
                       "TreeMerger(projectRoot: 'input:/repo', under: 'inner', input: [\"leaf\": \(stampedTreeNode)]).files")
    }

    /// The expression an `OutputFile` publishes.
    private func wrapped(_ outputFile: GraphSpecNode) throws -> GraphSpecNode {
        try XCTUnwrap(outputFile.inputs.first { $0.portName == OutputFile.inputPort }?.wires.first?.node)
    }

    /// The node the wire named `name` of `specNode` comes from.
    private func source(_ name: String, of specNode: GraphSpecNode) throws -> GraphSpecNode {
        try XCTUnwrap(specNode.inputs.lazy.flatMap(\.wires).first { $0.name == name }?.node)
    }

    /// Whether two nodes hold their inputs in one array's storage: what copies of one value
    /// do, and what two values filled apart never do.
    private func shareStorage(_ lhs: GraphSpecNode, _ rhs: GraphSpecNode) -> Bool {
        lhs.inputs.withUnsafeBufferPointer { left in
            rhs.inputs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    /// A plain product and a tree product share a folder — the executable beside the
    /// compiled resources is the whole point.
    func test_aTreeProductAndAPlainProductShareAFolder() throws {
        let output = try process(formula: """
            product 'Hello.app/Hello' = SettingsLiteral(role: 'exe').output
            product 'Hello.app/' = \(treeNode)
            """, trees: ["output:/repo/Hello.app": try tree(["Assets.car"])])

        XCTAssertEqual(try XCTUnwrap(output.inputWireSpecs[ProjectBuilder.productInputPort]).keys.sorted(),
                       ["output:/repo/Hello.app/Assets.car", "output:/repo/Hello.app/Hello"])
    }

    /// Two products at one path would be two nodes with one name in one folder. The
    /// formula is wrong, and the builder says so rather than letting one win.
    func test_twoProductsAtOnePathAreAnError() throws {
        XCTAssertThrowsError(try process(formula: """
            product 'Hello.app/Assets.car' = SettingsLiteral(role: 'exe').output
            product 'Hello.app/' = \(treeNode)
            """, trees: ["output:/repo/Hello.app": try tree(["Assets.car"])])) { error in
            XCTAssertTrue("\(error)".contains("Hello.app/Assets.car"), "\(error)")
        }
    }

    // MARK: - Wildcards

    /// `**` passes over a dot-named file, and a pattern whose last segment is one's exact
    /// name matches it, as a push takes one (B-77 item 5): a vendored crate's checksum
    /// file, which cargo refuses the crate without.
    func test_aDotNamedFileIsMatchedOnlyByItsExactName() throws {
        let vendor = "input:/app/Dependencies/Cargo"
        let listings: [String: [FolderManifestEntry]] = [
            vendor: [.init(name: "zeroize-1.9.1", isFolder: true, isPinned: true)],
            "\(vendor)/zeroize-1.9.1": [.init(name: ".cargo-checksum.json", isFolder: false, isPinned: true),
                                        .init(name: ".cargo_vcs_info.json", isFolder: false, isPinned: true),
                                        .init(name: "Cargo.toml", isFolder: false, isPinned: true)],
        ]
        let tree = try FolderSubtreeManifest.folding(at: vendor, listings: listings)

        XCTAssertEqual(try ProjectBuilder.wildcardMatch(pattern: "\(vendor)/**", folderPath: vendor, tree: tree),
                       ["\(vendor)/zeroize-1.9.1/Cargo.toml"])
        XCTAssertEqual(try ProjectBuilder.wildcardMatch(pattern: "\(vendor)/*/.cargo-checksum.json", folderPath: vendor, tree: tree),
                       ["\(vendor)/zeroize-1.9.1/.cargo-checksum.json"])
        XCTAssertEqual(try ProjectBuilder.wildcardMatch(pattern: "\(vendor)/*/.cargo*", folderPath: vendor, tree: tree), [])
    }
}
