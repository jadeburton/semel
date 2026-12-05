// ShellScriptPhase.swift
// SemelApple
//
// A target's run-script phase that runs on the bundle once it is assembled (B-172), as
// Xcode runs one: the script, by `/bin/sh -c`, with the target's build settings in its
// environment, the bundle laid where `TARGET_BUILD_DIR` says, and the files it reads laid
// at their paths, `SRCROOT` the project's folder among them. What it publishes is what the
// script added to the bundle or changed in it, which the bundle takes in.
//
// What a script reads is what the converter wires: the paths its phase declares, and
// every `${SRCROOT}/…` path its text names — an app's copy of a gitignored
// `GoogleService-Info.plist`, which a script tests for with `[ -f … ]`. A file not there
// is not laid, so the test reads as it would on a checkout without it. A script that
// reaches anywhere else — Xcode's folders, the network — finds nothing there.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

struct ShellScriptPhaseConfiguration {
    /// `enabled=true`, the project's choice in its config: a script runs only in a project
    /// that says it may. A script can reach anything — NetNewsWire's run `xcrun swift` over
    /// a file of their own, which a sandbox does not hold — so a project that has not said so
    /// builds as it did before Semel ran any, and needs no shell among its tools.
    let enabled: Bool
    /// The shell, when the phase runs.
    let toolDescriptor: ToolDescriptor?

    init(properties: [String: String]) throws {
        enabled = properties["enabled"] == "true"
        guard enabled else {
            toolDescriptor = nil
            return
        }
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
    }

    static let settingNamespace = "apple.shellScript"
}

public struct ShellScriptPhase: Node {
    public static let kind: UInt = 50

    // MARK: Ports

    static let configuration = "configuration"
    /// The bundle as assembled so far, one wire keyed by the bundle's folder name.
    static let bundle = "bundle"
    /// The files the script reads, each keyed by its path in the input file system.
    static let files = "files"
    /// What the script added to the bundle or changed in it, as a tree relative to the bundle.
    static let added = "added"
    static let infoLog = "infoLog"
    static let errorLog = "errorLog"

    /// The script, base64: a formula's string holds no newline and no quote safely.
    static let scriptProperty = "script"
    /// The environment the script runs with, JSON: the target's build settings and the
    /// folders, relative to the sandbox, Xcode names in it.
    static let environmentProperty = "environment"

    static let notEnabled = "Not run: the project's config does not say apple.shellScript.enabled=true.\n"

    /// Where the bundle is laid, `TARGET_BUILD_DIR`.
    static let productsFolder = "products"

    /// The system's `/bin/sh`, versioned by what it says of itself; the system's build is
    /// the rest of what a script runs, `cp` and the like (`HostOperatingSystem`).
    static var finder: ToolFinder {
        ToolFinder(name: "sh", locate: { FileManager.default.isExecutableFile(atPath: "/bin/sh") ? "/bin/sh" : nil },
                   version: { path in
                       MachineQuery.toolchainAnswer(of: path, ["--version"])?
                           .split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) }
                   })
    }

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(bundle), .optional(files, .many)],
        outputPorts: [added, infoLog, errorLog],
        // A file the script names may be one this checkout lacks — a gitignored
        // configuration the script copies when it is there — and the script runs without it.
        inputPortsToleratingAbsentValue: [files]
    )

    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.bundle]?.keys.min().map { .product(path: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try ShellScriptPhaseConfiguration(properties: [String: String](plainText: configurationText))
        // A project that has not said its scripts may run: the bundle as it is, and the log says so.
        guard configuration.enabled, let toolDescriptor = configuration.toolDescriptor else {
            return .init(outputValues: [Self.added:    .value(try TreeManifest(entries: []).toJSON().intern()),
                                        Self.infoLog:  .value(try Self.notEnabled.intern()),
                                        Self.errorLog: .value(try "".intern())],
                         inputWireSpecs: [:])
        }
        guard let encoded = thisNode.properties[Self.scriptProperty], let data = Data(base64Encoded: encoded),
              let script = String(data: data, encoding: .utf8) else {
            throw ErrorCondition.propertyMissing(type: "ShellScriptPhase", property: Self.scriptProperty, alternatives: [])
        }
        let environmentJSON = thisNode.properties[Self.environmentProperty] ?? "{}"
        guard let environment = try JSONSerialization.jsonObject(with: Data(environmentJSON.utf8)) as? [String: String] else {
            throw ErrorCondition.propertyNotOfForm(type: "ShellScriptPhase", property: Self.environmentProperty, form: .jsonStringDictionary)
        }

        let bundleWire = try input.onlyWire(onRequiredPort: Self.bundle)
        let bundleName = bundleWire.key
        let bundle: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try bundleWire.value.expectValue().resolveAsString())
        let bundleFolder = "\(Self.productsFolder)/\(bundleName)"
        var laid: [FileNameAndContent] = bundle.entries.map { entry in
            switch entry.content {
            case .file(let hash, _):
                return FileNameAndContent(filePath: "\(bundleFolder)/\(entry.path)", hash: hash, mode: entry.mode)
            case .symbolicLink(let target):
                return FileNameAndContent(symbolicLinkAt: "\(bundleFolder)/\(entry.path)", target: target)
            }
        }
        // A file that is not there — a gitignored one this checkout lacks — is not laid.
        for (path, value) in (input.inputValues[Self.files] ?? [:]).sorted(by: { $0.key < $1.key }) {
            if case .value(let hash) = value {
                laid.append(FileNameAndContent(filePath: path, hash: hash))
            }
        }

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: toolDescriptor,
                                                        namespace: ShellScriptPhaseConfiguration.settingNamespace)
        let result = try tool.execute(arguments: ["-c", script],
                                      environment: environment.merging(["TARGET_BUILD_DIR": Self.productsFolder,
                                                                        "BUILT_PRODUCTS_DIR": Self.productsFolder]) { _, folder in folder },
                                      inputFiles: laid,
                                      expectedOutputFileNames: [],
                                      expectedOutputFolders: [Self.productsFolder])
        let logs: [String: NodeValue] = [Self.infoLog:  .value(try result.infoOutput.intern()),
                                         Self.errorLog: .value(try result.errorOutput.intern())]
        guard result.exitCode == 0 else {
            let failure = try result.failureDocument(tool: "sh", subject: .product(path: bundleName)).published()
            return .init(outputValues: [Self.added: failure].merging(logs) { _, log in log }, inputWireSpecs: [:])
        }

        // What the script added or changed: a file the bundle did not have, or had with
        // other bytes. A file the script took out is not said: a bundle takes nothing out.
        var before: [String: String] = [:]
        for entry in bundle.entries {
            if case .file(let hash, _) = entry.content {
                before[entry.path] = hash
            }
        }
        let prefix = "\(bundleName)/"
        let added = (result.outputTrees[Self.productsFolder] ?? []).compactMap { entry -> TreeManifestEntry? in
            guard entry.path.hasPrefix(prefix), case .file(let hash, _) = entry.content else {
                return nil
            }
            let path = String(entry.path.dropFirst(prefix.count))
            return before[path] == hash ? nil : TreeManifestEntry(path: path, hash: hash, mode: entry.mode ?? FileMetadata.defaultMode)
        }
        return .init(outputValues: [Self.added: .value(try TreeManifest(entries: added.sorted { $0.path < $1.path }).toJSON().intern())]
                        .merging(logs) { _, log in log },
                     inputWireSpecs: [:])
    }
}
