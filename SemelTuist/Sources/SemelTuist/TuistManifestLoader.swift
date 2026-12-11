//
//  TuistManifestLoader.swift
//  SemelTuist
//
//  Reads a `Project.swift` the way Tuist does, without Tuist: the Swift driver's immediate
//  mode compiles the manifest against ProjectDescription and runs it with `--tuist-dump`,
//  and the project it prints between ProjectDescription's markers is read into the typed
//  `TuistProjectDescription` this node publishes.
//
//  `swift <file>` is a machine tool, run in the sandbox like `swift package dump-package`
//  — which compiles and runs a `Package.swift` the same way — and confined: a manifest is
//  a program, and a program that reached the network or wrote outside its sandbox would
//  make the description depend on more than its inputs. The ProjectDescription module and
//  its library are inputs too, built in the graph by `SwiftCompiler` and `SwiftLinker`
//  from the vendored sources (`TuistProjectConverter.descriptionLibrarySpecs`), so an
//  edited manifest, a changed source of the API and another compiler all run it again,
//  and nothing else does.

import Foundation
import SemelDatabaseModels
import SemelNodeKit

// MARK: - Configuration

struct TuistManifestLoaderConfiguration {
    let toolDescriptor: ToolDescriptor
    /// The macOS SDK the manifest is compiled against, by path: the Mac runs it, whatever
    /// platform the project builds for. A machine setting, with its fingerprint beside it.
    let sdkPath: String

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        sdkPath = required.value(sdkPathSettingKey)
        try required.check()
    }

    /// `tuist.manifestLoader`.
    static let settingNamespace = derivedSettingNamespace(forTypeName: "TuistManifestLoader")
}

// MARK: - Node

struct TuistManifestLoader: Node {
    public static let kind: UInt = 60

    // MARK: Ports

    static let configuration = "configuration"
    /// The `Project.swift`, one wire, keyed by its path in the input file system.
    static let manifest = "manifest"
    /// `ProjectDescription.swiftmodule`, as `SwiftCompiler` writes it for the Mac.
    static let descriptionModule = "descriptionModule"
    /// `libProjectDescription.dylib`, as `SwiftLinker` links it for the Mac.
    static let descriptionLibrary = "descriptionLibrary"
    /// The project, `TuistProjectDescription` as canonical JSON.
    static let description = "description"
    /// What the manifest printed outside the markers, and the tool's warnings.
    static let infoLog = "infoLog"

    /// The folder the module and the library are laid in, which `-I` and `-L` name.
    static let descriptionFolder = "tuist-description"
    static let moduleName = "ProjectDescription"
    static let moduleFileName = "ProjectDescription.swiftmodule"
    static let libraryFileName = "libProjectDescription.dylib"
    /// The argument ProjectDescription looks for before it prints the project.
    static let dumpArgument = "--tuist-dump"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(manifest), .required(descriptionModule), .required(descriptionLibrary)],
        outputPorts: [description, infoLog]
    )

    // MARK: - Inputs

    struct Inputs {
        let configuration: TuistManifestLoaderConfiguration
        let manifestPath: String
        let files: [FileNameAndContent]

        init(input: ProcessInput) throws {
            let configurationText = try input.onlyWire(onRequiredPort: TuistManifestLoader.configuration)
                .value.expectValue().resolveAsString()
            configuration = try .init(properties: [String: String](plainText: configurationText))
            let manifestWire = try input.onlyWire(onRequiredPort: TuistManifestLoader.manifest)
            let moduleWire   = try input.onlyWire(onRequiredPort: TuistManifestLoader.descriptionModule)
            let libraryWire  = try input.onlyWire(onRequiredPort: TuistManifestLoader.descriptionLibrary)
            manifestPath = manifestWire.key
            files = [
                FileNameAndContent(filePath: manifestWire.key, hash: try manifestWire.value.expectValue()),
                FileNameAndContent(filePath: "\(TuistManifestLoader.descriptionFolder)/\(TuistManifestLoader.moduleFileName)",
                                   hash: try moduleWire.value.expectValue()),
                FileNameAndContent(filePath: "\(TuistManifestLoader.descriptionFolder)/\(TuistManifestLoader.libraryFileName)",
                                   hash: try libraryWire.value.expectValue()),
            ]
        }
    }

    /// The command line: the manifest compiled in immediate mode against the module, the
    /// library loaded from beside it, warnings off as Tuist turns them off, and the Clang
    /// module cache in the sandbox's derived-state folder rather than the user's.
    static func arguments(manifestPath: String, sdkPath: String) -> [String] {
        ["-suppress-warnings",
         "-sdk", sdkPath,
         "-module-cache-path", "\(ToolSandbox.derivedStateFolderName)/module-cache",
         "-I", descriptionFolder,
         "-L", descriptionFolder,
         "-l\(moduleName)",
         manifestPath,
         dumpArgument]
    }

    // MARK: - Processing

    /// The `swift` binary, the macOS SDK the manifest compiles against, and the launcher
    /// that confines the run.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let properties = [String: String](plainText: configurationText)
        let parts = [toolBinaryCacheKeyMaterial(configuration: properties),
                     sdkCacheKeyMaterial(sdkPathIn: properties),
                     ToolSandbox.confinementCacheKeyMaterial]
        return parts.compactMap { $0 }.joined(separator: "\n")
    }

    /// A manifest's failure belongs to its project, named by the manifest's path.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.manifest]?.keys.min().map { .project(path: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let inputs = try Inputs(input: input)
        let subject = ErrorDocument.Subject.project(path: inputs.manifestPath)
        let tool = try ToolRunnerRegistry.instance.tool(descriptor: inputs.configuration.toolDescriptor,
                                                        namespace:  TuistManifestLoaderConfiguration.settingNamespace)
        var standardOutput = ""
        var standardError  = ""
        let result = try tool.execute(
            arguments: Self.arguments(manifestPath: inputs.manifestPath, sdkPath: inputs.configuration.sdkPath),
            environment: [ToolSandbox.confinementKey: "true"],
            inputFiles: inputs.files,
            expectedOutputFileNames: [],
            expectedOutputFolders: [],
            output: .init(logError:   { standardError += $0 },
                          logMessage: { standardOutput += $0 },
                          write:      { _, _ in }))

        guard result.exitCode == 0 else {
            let failure = try ErrorDocument.tool(text: standardError + standardOutput, tool: "swift", status: result.exitCode,
                                                 subject: subject).published()
            return .init(outputValues: [Self.description: failure, Self.infoLog: failure], inputWireSpecs: [:])
        }
        let description: TuistProjectDescription
        do {
            let json = try TuistManifestDump.json(inOutput: standardOutput)
            description = try TuistManifestDump.project(fromJSON: json, callerRoot: result.resolvedSandboxPath)
        } catch let failure as TuistManifestDump.Failure {
            let document = try ErrorDocument.engine(.manifestUnreadable(path: inputs.manifestPath, reason: failure.description),
                                                    subject: subject).published()
            return .init(outputValues: [Self.description: document, Self.infoLog: document], inputWireSpecs: [:])
        }
        let printed = Self.printedOutsideMarkers(standardOutput)
        let log = [printed, standardError.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty }
        return .init(outputValues: [Self.description: .value(try description.canonicalJSON().intern()),
                                    Self.infoLog:     .value(try log.joined(separator: "\n").intern())],
                     inputWireSpecs: [:])
    }

    /// What the manifest printed before the start marker and after the end marker: its
    /// own `print`s, which Tuist shows as notices.
    static func printedOutsideMarkers(_ output: String) -> String {
        guard let start = output.range(of: TuistManifestDump.startMarker),
              let end = output.range(of: TuistManifestDump.endMarker, options: .backwards) else {
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let before = output[output.startIndex..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let after  = output[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return [before, after].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
