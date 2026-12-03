// CargoLibrary.swift
// SemelRust
//
// A Rust crate's static library, built by cargo for the platform being built, and published
// as an `.xcframework` slice is (B-172): the library on `libraries`, the headers it is
// imported through on `headers`, no framework. So a Swift package's binary target whose
// `.xcframework` is made from a crate — NearbyChat's `nearby_chat_olmFFI`, which its
// `scripts/build-apple.sh` makes with cargo, `lipo` and `xcodebuild -create-xcframework` —
// is this node in its place, and whatever links or imports the target is wired as it would
// be to the slice.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

public struct CargoLibrary: Node {
    public static let kind: UInt = 48

    /// 3: each vendored crate's checksum file keeps the crate's checksum and lists no files,
    /// and the crate is laid at the sandbox's root (2 was a step towards it, never merged).
    public static let implementationVersion = 3

    // MARK: Ports

    /// `rust.cargo`: the tool, the rustc beside it, and the library's name.
    static let configuration = "configuration"
    /// The settings naming the target triple the library is linked into, the Swift
    /// linker's, as an `XCFrameworkSliceSelector` is wired: one formula builds for any
    /// platform.
    static let platform = "platform"
    /// The crate's files, each keyed by its input path below the `crateFolder` property.
    static let crate = "crate"
    /// The vendored crates' files, each keyed by its input path below `vendorFolder`.
    static let vendor = "vendor"
    /// The headers the library is imported through, a tree, at most one wire: the
    /// bindings' C side, which `UniffiBindgen` writes. Published on `headers` as they are.
    static let headersInput = "headers"

    static let frameworks = "frameworks"
    static let embeddedFrameworks = "embeddedFrameworks"
    static let libraries = "libraries"
    static let headers = "headers"
    static let infoLog = "infoLog"
    static let errorLog = "errorLog"

    /// The crate's folder and the vendored crates' folder in the input file system: what
    /// the wires' keys are relative to.
    static let crateFolderProperty = "crateFolder"
    static let vendorFolderProperty = "vendorFolder"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(platform), .optional(crate, .many), .optional(vendor, .many),
                     .optional(headersInput)],
        outputPorts: [frameworks, embeddedFrameworks, libraries, headers, infoLog, errorLog]
    )

    // MARK: Processing

    /// The binaries behind the tool version the configuration names: cargo, and the rustc
    /// and compiler library beside it (B-17).
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    /// A failure belongs to the library.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        thisNode.properties[Self.crateFolderProperty].map { .source(path: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try CargoConfiguration(properties: [String: String](plainText: configurationText))
        let platformText = try input.onlyWire(onRequiredPort: Self.platform).value.expectValue().resolveAsString()
        var platformSettings = RequiredSettings(properties: [String: String](plainText: platformText), namespace: "swift.linker")
        let appleTarget = platformSettings.value("target")
        try platformSettings.check()
        guard let target = RustTarget(appleTarget: appleTarget) else {
            throw ErrorCondition.noRustTarget(appleTarget: appleTarget)
        }
        let crateFolder = try property(Self.crateFolderProperty)
        let vendorFolder = try property(Self.vendorFolderProperty)

        let inputFiles = try CargoSandbox.files(on: Self.crate, of: input, below: crateFolder, under: CargoSandbox.crateFolder)
            + CargoSandbox.vendorFiles(on: Self.vendor, of: input, below: vendorFolder)
            + CargoSandbox.homeFiles()
        var environment = CargoSandbox.environment(configuration: configuration)
        environment[target.deploymentVariable] = target.deploymentVersion
        let library = "lib\(configuration.library).a"
        let libraryPath = "\(CargoSandbox.targetFolder)/\(target.triple)/release/\(library)"

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace: CargoConfiguration.settingNamespace)
        let result = try tool.execute(arguments: ["build", "--lib", "--target", target.triple]
                                                 + CargoSandbox.pinnedArguments(configuration: configuration),
                                      environment: environment,
                                      inputFiles: inputFiles,
                                      expectedOutputFileNames: [libraryPath])
        let subject = errorSubject(input: input)
        let logs: [String: NodeValue] = [Self.infoLog:  .value(try result.infoOutput.intern()),
                                         Self.errorLog: .value(try result.errorOutput.intern())]
        // A failure is on every port a consumer reads, as a slice selector's is.
        func failed(_ document: NodeValue) -> ProcessOutput {
            let ports = [Self.frameworks, Self.embeddedFrameworks, Self.libraries, Self.headers]
            return .init(outputValues: Dictionary(uniqueKeysWithValues: ports.map { ($0, document) }).merging(logs) { _, log in log },
                         inputWireSpecs: [:])
        }
        let built = try result.asOutputNodeValue(tool: "cargo", subject: subject)
        guard case .value(let hash) = built else {
            return failed(built)
        }
        guard !ToolSandbox.names(sandboxPath: result.resolvedSandboxPath, in: try hash.resolve()) else {
            return failed(try ErrorDocument.engine(.toolOutputNamesItsSandbox(tool: "cargo", file: library), subject: subject).published())
        }

        let empty = NodeValue.value(try TreeManifest(entries: []).toJSON().intern())
        let libraries = TreeManifest(entries: [TreeManifestEntry(path: library, hash: hash, mode: FileMetadata.defaultMode)])
        let headers = try input.onlyWire(onOptionalPort: Self.headersInput)?.value ?? empty
        return .init(outputValues: [Self.frameworks:         empty,
                                    Self.embeddedFrameworks: empty,
                                    Self.libraries:          .value(try libraries.toJSON().intern()),
                                    Self.headers:            headers].merging(logs) { _, log in log },
                     inputWireSpecs: [:])
    }

    private func property(_ name: String) throws -> String {
        guard let value = thisNode.properties[name], !value.isEmpty else {
            throw ErrorCondition.propertyMissing(type: "CargoLibrary", property: name, alternatives: [])
        }
        return value
    }
}
