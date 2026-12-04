//
//  DebugSymbols.swift
//  SemelApple
//
//  What a release build does with the debug information its compiles wrote: `dsymutil`
//  gathers it from the objects into the executable's dSYM, which symbolicates a crash or a
//  stack from the shipped build, and `strip` takes the symbols out of the executable that
//  ships, as Xcode does for a configuration whose `DEBUG_INFORMATION_FORMAT` is
//  `dwarf-with-dsym` when it archives. Stripping keeps the executable's UUID, which is how a
//  dSYM is matched to it.
//
//  The linker names each object in the executable's debug map by its path in the link's
//  sandbox (`-oso_prefix .`), so `DSYMGenerator` is given the same objects, laid at the same
//  places: the link's own object wires, files at their keys and trees under `objects/`.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - dsymutil

struct DSYMGeneratorConfiguration {
    let toolDescriptor: ToolDescriptor

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
    }

    /// Pinned, like every Apple platform node's: under `apple.`.
    static let settingNamespace = "apple.dsymGenerator"
}

/// The dSYM of one linked executable, as a tree: `Contents/Info.plist` and
/// `Contents/Resources/DWARF/<executable>`, for a product such as `App.app.dSYM/`.
public struct DSYMGenerator: Node {
    public static let kind: UInt = 52
    public static let implementationVersion = 1

    // MARK: Ports

    static let configuration = "configuration"
    /// The linked executable before it is stripped, one wire, keyed by its name.
    static let executable = "executable"
    /// The link's object files, each at its key, as the linker had them.
    static let input = "input"
    /// The link's object trees, merged under `objects/`, as the linker had them.
    static let objectTrees = "objectTrees"
    static let dsym = "dsym"
    static let infoLog = "infoLog"
    static let errorLog = "errorLog"

    /// Where dsymutil writes the bundle in the sandbox; the tree is published from inside it.
    static let outputFolder = "dsym"
    /// Where the linker laid its object trees (`SwiftLinker`), which the debug map names.
    static let objectsFolder = "objects"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(executable), .optional(input, .many), .optional(objectTrees, .many)],
        outputPorts: [dsym, infoLog, errorLog]
    )

    /// dsymutil's own bytes: the dSYM is what that dsymutil makes of the objects.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.executable]?.keys.min().map { .product(path: "\($0).dSYM") }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try DSYMGeneratorConfiguration(properties: [String: String](plainText: configurationText))
        let executable = try input.onlyWire(onRequiredPort: Self.executable)

        // Sorted: dsymutil reads them through the debug map, but a list made from a
        // dictionary would lay them in an order seeded per process.
        var inputFiles = [FileNameAndContent(filePath: executable.key, hash: try executable.value.expectValue())]
        for (path, value) in try input.wires(on: Self.input).sorted(by: { $0.key < $1.key }) {
            inputFiles.append(FileNameAndContent(filePath: path, hash: try value.expectValue()))
        }
        inputFiles += try TreeManifest.mergedInputFiles(in: input, port: Self.objectTrees, under: Self.objectsFolder)

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace: DSYMGeneratorConfiguration.settingNamespace)
        let result = try tool.execute(arguments: [executable.key, "-o", Self.outputFolder],
                                      environment: [:],
                                      inputFiles: inputFiles,
                                      expectedOutputFileNames: [],
                                      expectedOutputFolders: [Self.outputFolder])

        let subject = ErrorDocument.Subject.product(path: "\(executable.key).dSYM")
        var tree = try result.asTreeNodeValue(folder: Self.outputFolder, tool: "dsymutil", subject: subject)
        // dsymutil says when it could not read an object the debug map names, and still
        // writes a dSYM without that object's code: a failure, not a thinner dSYM.
        if case .value = tree, result.errorOutput.contains("unable to open object file") || result.errorOutput.contains("no such file") {
            tree = try ErrorDocument.tool(text: result.errorOutput, tool: "dsymutil", status: result.exitCode, subject: subject).published()
        }
        if case .value = tree {
            for entry in result.outputTrees[Self.outputFolder] ?? [] {
                guard case .file(let hash, _) = entry.content else {
                    continue
                }
                if ToolSandbox.names(sandboxPath: result.resolvedSandboxPath, in: try hash.resolve()) {
                    tree = try ErrorDocument.engine(.toolOutputNamesItsSandbox(tool: "dsymutil", file: entry.path), subject: subject).published()
                    break
                }
            }
        }
        return .init(outputValues: [Self.dsym:     tree,
                                    Self.infoLog:  .value(try result.infoOutput.intern()),
                                    Self.errorLog: .value(try result.errorOutput.intern())],
                     inputWireSpecs: [:])
    }
}

// MARK: - strip

struct SymbolStripperConfiguration {
    let toolDescriptor: ToolDescriptor
    /// Xcode's `STRIP_STYLE`: `all`, every symbol but those the dynamic linker needs, an
    /// application's; `non-global`, `-x`; `debugging`, `-S`. A literal.
    let style: String

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
        style = properties["style"] ?? "all"
        guard Self.styleFlags[style] != nil else {
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).style", value: style,
                                                    accepted: Self.styleFlags.keys.sorted())
        }
    }

    /// Xcode's flags for each style (`StripSymbols.xcspec`): none for `all`.
    static let styleFlags: [String: [String]] = ["all": [], "non-global": ["-x"], "debugging": ["-S"]]

    static let settingNamespace = "apple.symbolStripper"
}

/// One executable, stripped as the style says, for the bundle that ships.
public struct SymbolStripper: Node {
    public static let kind: UInt = 53
    public static let implementationVersion = 1

    static let configuration = "configuration"
    /// The linked executable, one wire, keyed by its name.
    static let executable = "executable"
    static let output = "output"
    static let infoLog = "infoLog"

    static let outputName = "stripped"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(executable)],
        outputPorts: [output, infoLog]
    )

    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.executable]?.keys.min().map { .product(path: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try SymbolStripperConfiguration(properties: [String: String](plainText: configurationText))
        let executable = try input.onlyWire(onRequiredPort: Self.executable)

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace: SymbolStripperConfiguration.settingNamespace)
        let flags = SymbolStripperConfiguration.styleFlags[configuration.style] ?? []
        let result = try tool.execute(arguments: flags + ["-o", Self.outputName, executable.key],
                                      environment: [:],
                                      inputFiles: [FileNameAndContent(filePath: executable.key, hash: try executable.value.expectValue())],
                                      expectedOutputFileNames: [Self.outputName],
                                      expectedOutputFolders: [])
        return .init(outputValues: [Self.output:  try result.asOutputNodeValue(tool: "strip", subject: .product(path: executable.key)),
                                    Self.infoLog: .value(try result.infoOutput.intern())],
                     inputWireSpecs: [:])
    }
}
