// SwiftModuleScanner.swift
// SemelSwift
//
// swiftc's dependency scan over the command a module's compile runs: which clang modules the
// compile reaches in the Swift importer's context, and the command that builds each (#276,
// milestone 3).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// Scans one Swift module's compile for the clang modules it imports, as the compile would
/// load them, and publishes what it found as a `SwiftModuleScan`.
///
/// Demanded by a `SwiftCompiler` with `explicitModules` once its sources are all in, with
/// that compile's own inputs: each static wire the compile places by its source
/// (`ProcessInput.source(ofWire:onPort:)`), on a port of the same name here, and each source
/// and module map its walks found as the `StaticFile` the compile demanded, by the same wire
/// names. So the sandbox here is the compile's, file for file, and the command is the one it
/// runs with its modules implicit — its language, its derived state and its search paths,
/// built by the same functions (`SwiftCompiler.languageArguments`,
/// `SwiftCompiler.searchAndSourceArguments`) — with `-scan-dependencies` for `-c` and no
/// outputs. Its module cache is the sandbox's, as the compile's is: swiftc's scanner builds
/// scanning modules there.
///
/// `swiftc -scan-dependencies` is a tool run like any other, with no helper: swiftc ships
/// the scanner. It writes absolute paths; this node makes those below its sandbox relative
/// and fails, naming it, on any other that is neither the SDK's, the platform's nor the
/// toolchain's (`SwiftModuleScan.init(raw:sdkPath:sandboxPaths:machineRoots:)`).
public struct SwiftModuleScanner: Node {
    public static let kind: UInt = 66
    /// 2: the key holds the toolchain's prebuilt modules, and of the platform's `Developer`
    /// folder a scan accepts only what swiftc's fingerprint covers.
    public static let implementationVersion = 2

    static let scan     = "scan"
    static let errorLog = "errorLog"
    static let infoLog  = "infoLog"

    /// Where swiftc writes what it found, in the sandbox: a name no input takes.
    static let scanFileName = "module-scan.json"

    public static let descriptor = NodeDescriptor(
        inputPorts: [
            .required(SwiftCompiler.configuration),
            .optional(SwiftCompiler.inputExtraSourceFiles, .many),
            .optional(SwiftCompiler.inputModules, .many),
            .optional(SwiftCompiler.inputModuleTrees, .many),
            .optional(SwiftCompiler.inputFrameworkTrees, .many),
            .optional(SwiftCompiler.bridgingHeader),
            .optional(SwiftCompiler.headerTrees, .many),
            .optional(SwiftCompiler.includeTrees, .many),
            .optional(SwiftCompiler.macroExecutables, .many),
            // Static here, since the compile demands this node with its walks done.
            .optional(SwiftCompiler.inputSourceFiles, .many),
            .optional(SwiftCompiler.inputModuleMapFiles, .many),
        ],
        outputPorts: [scan, errorLog, infoLog]
    )

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    // MARK: The demand

    /// What a compile demands to have its module scanned: this node wired as the compile
    /// is, each static wire by its source, and `sourceFiles` and `moduleMapFiles`, the
    /// compile's own demands on its dynamic ports, by the same wire names. Read at `scan`.
    static func spec(demandedBy input: ProcessInput,
                     sourceFiles: [String: GraphSpecNode],
                     moduleMapFiles: [String: GraphSpecNode]) -> GraphSpecNode {
        var inputs: [String: [String: GraphSpecNode]] = [:]
        for port in SwiftCompiler.portsAScanReads {
            let wires = (input.inputValues[port] ?? [:]).keys.sorted()
            guard !wires.isEmpty else {
                continue
            }
            var sources: [String: GraphSpecNode] = [:]
            for wire in wires {
                sources[wire] = input.source(ofWire: wire, onPort: port)
            }
            inputs[port] = sources
        }
        if !sourceFiles.isEmpty {
            inputs[SwiftCompiler.inputSourceFiles] = sourceFiles
        }
        if !moduleMapFiles.isEmpty {
            inputs[SwiftCompiler.inputModuleMapFiles] = moduleMapFiles
        }
        return GraphSpecNode(SwiftModuleScanner.self, inputs: inputs).port(scan)
    }

    // MARK: The command

    struct Command {
        let arguments: [String]
        /// The arguments built from settings, so a swiftc diagnostic about one of them can
        /// name the key behind it (B-98).
        let settings: [SettingArgument]
        let inputFiles: [FileNameAndContent]
        let sdkPath: String
    }

    /// The compile's command with its modules implicit, as a scan: what comes before `-c`,
    /// the optimisation level and debug information the importer is told, the derived state
    /// and what reads the sources — and no output but the scan.
    static func command(inputs: SwiftCompiler.SwiftCompilerInputs) throws -> Command {
        let language = try SwiftCompiler.languageArguments(configuration: inputs.configuration)
        // One module, whatever the compile's mode: the driver refuses one `-o` for several
        // sources otherwise, and the clang modules' commands are the same either way. No
        // precompiled bridging header, as the explicit compile has none: swiftc 6.4.2's
        // scanner crashes (signal 11, resolving Foundation's overlay) on a bridging header
        // that imports a module unless told so, and with a header to precompile it scans
        // every module `-fmodule-related-to-pch`.
        var arguments = ["-scan-dependencies"] + language.arguments + ["-whole-module-optimization", "-disable-bridging-pch"]
        if let optimisation = try swiftOptimisationFlag(inputs.configuration.optimisationLevel) {
            arguments.append(optimisation)
        }
        if inputs.configuration.debugInformation {
            arguments += ["-g", "-Xfrontend", "-no-clang-module-breadcrumbs"]
        }
        arguments += SwiftCompiler.derivedStateArguments
        arguments += SwiftCompiler.searchAndSourceArguments(inputs: inputs)
        arguments += ["-o", scanFileName]
        return Command(arguments: arguments, settings: language.settings,
                       inputFiles: inputs.sourceFiles + SwiftCompiler.filesBesideTheSources(inputs: inputs),
                       sdkPath: language.sdkPath)
    }

    // MARK: Processing

    /// A scan's failure belongs to the module it scans.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.reportedSetting("moduleName", onPort: SwiftCompiler.configuration).map { .target(name: $0) }
    }

    /// `machineRoots=<folders>`: where a scan's absolute paths may be, as
    /// `SwiftModuleScan.machineRoots` finds them on this machine for the swiftc and the SDK
    /// a configuration names. The scan keeps those paths — `-sdk`, `-resource-dir` in the
    /// toolchain, a framework's map by whichever of the SDK's names swiftc met it by — so
    /// what it publishes depends on where they are, which the fingerprints do not say: they
    /// are in the key by their paths. Nil when this machine has no such swiftc or SDK, which
    /// fails the scan when it runs.
    static func machineRootsCacheKeyMaterial(configuration properties: [String: String]) -> String? {
        guard let swiftcPath = swiftcPath(configuration: properties),
              let sdkPath = resolveSDKPath(sdk: properties["sdk"] ?? defaultSDKName) else {
            return nil
        }
        let roots = SwiftModuleScan.machineRoots(sdkPath: sdkPath, swiftcPath: swiftcPath)
        return "machineRoots=\(roots.joined(separator: ","))"
    }

    /// `prebuiltModules=<fingerprint>`: the toolchain's prebuilt Swift modules for the SDK a
    /// configuration names, `<toolchain>/usr/lib/swift/<sdk>/prebuilt-modules`, which no byte
    /// of swiftc says. They decide what an explicit compile loads for the SDK's Swift
    /// modules, and which of them a scan finds a compiled module for — a module without one
    /// leaves the compile implicit — so the scanner and an explicit compile key on them.
    /// `none` when the toolchain has no such folder; nil when this machine has no such
    /// swiftc, which fails the run.
    static func prebuiltModulesCacheKeyMaterial(configuration properties: [String: String]) -> String? {
        guard let swiftcPath = swiftcPath(configuration: properties) else {
            return nil
        }
        let folder = prebuiltModulesFolder(swiftcPath: swiftcPath, sdk: properties["sdk"] ?? defaultSDKName)
        return "prebuiltModules=\(machineFolderFingerprint(atPath: folder) ?? "none")"
    }

    /// `<toolchain>/usr/lib/swift/<sdk>/prebuilt-modules` for a swiftc at
    /// `<toolchain>/usr/bin/swiftc` and an SDK named as `xcrun` names it (`macosx`,
    /// `iphonesimulator`), which is how the toolchain names the folders.
    static func prebuiltModulesFolder(swiftcPath: String, sdk: String) -> String {
        URL(fileURLWithPath: swiftcPath).resolvingSymlinksInPath()
            .deletingLastPathComponent()   // bin
            .deletingLastPathComponent()   // usr
            .appendingPathComponent("lib/swift").appendingPathComponent(sdk).appendingPathComponent("prebuilt-modules").path
    }

    /// The path of the swiftc a configuration names, from the runner registered for it; nil
    /// when this machine has none, or it is no tool on disk.
    static func swiftcPath(configuration properties: [String: String]) -> String? {
        guard let identity = ToolDescriptor.Identity(properties: properties),
              let descriptor = ToolRunnerRegistry.instance.registeredDescriptor(matching: identity),
              let tool = try? ToolRunnerRegistry.instance.tool(descriptor: descriptor,
                                                               namespace: SwiftCompilerConfiguration.settingNamespace) else {
            return nil
        }
        return (tool as? LocalFileSystemTool)?.toolPath
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let inputs = try SwiftCompiler.SwiftCompilerInputs(input: input)
        // A source removed since the compile asked for this scan: the compile lets go of it
        // and asks again.
        guard inputs.removedFiles.isEmpty else {
            throw NodeError.inputValueInError
        }
        let command = try Self.command(inputs: inputs)
        let swiftc = try ToolRunnerRegistry.instance.tool(descriptor: inputs.configuration.toolDescriptor,
                                                          namespace:  SwiftCompilerConfiguration.settingNamespace)
        guard let swiftcPath = (swiftc as? LocalFileSystemTool)?.toolPath else {
            throw SwiftModuleError.swiftcPathUnknown
        }
        let result = try swiftc.execute(arguments: command.arguments,
                                        environment: inputs.configuration.environment,
                                        inputFiles: command.inputFiles,
                                        expectedOutputFileNames: [Self.scanFileName])

        let subject = ErrorDocument.Subject.target(name: inputs.configuration.moduleName)
        var scan = try result.asOutputNodeValue(tool: "swiftc", subject: subject, settings: command.settings)
        if case .value(let hash) = scan {
            let raw: SwiftModuleScan.Raw
            do {
                raw = try JSONDecoder().decode(SwiftModuleScan.Raw.self, from: Data(try hash.resolve()))
            } catch {
                throw SwiftModuleError.scanUnreadable(reason: "\(error)")
            }
            let sandbox = result.resolvedSandboxPath
            // swiftc names the sandbox by the path it was given or by its real one.
            let unprivate = sandbox.hasPrefix("/private/") ? String(sandbox.dropFirst("/private".count)) : sandbox
            let canonical = try SwiftModuleScan(raw: raw, sdkPath: command.sdkPath, sandboxPaths: [sandbox, unprivate],
                                                machineRoots: SwiftModuleScan.machineRoots(sdkPath: command.sdkPath,
                                                                                           swiftcPath: swiftcPath))
            scan = .value(try canonical.toJSON().intern())
        }
        return .init(outputValues: [Self.scan:     scan,
                                    Self.errorLog: .value(try result.errorOutput.intern()),
                                    Self.infoLog:  .value(try result.infoOutput.intern())],
                     inputWireSpecs: [:])
    }
}
