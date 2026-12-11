//
//  SemelTuist.swift
//  SemelTuist
//
//  What this package contributes, and how a host installs it: Tuist projects, read from
//  their manifests by Semel itself. The tools it runs — `swift` for a manifest, `swiftc`
//  for ProjectDescription — are the Swift toolchain's, which SemelSwift discovers.

import Foundation
import SemelNodeKit

public enum SemelTuist {

    /// Installs the node types and the config namespaces they read.
    ///
    /// Idempotent, because a host may call it more than once and every test calls it again.
    public static func register() throws {
        try TypeRegistry.register(types: [
            TuistManifestLoader.self,
            TuistProjectConverter.self,
        ])

        // A manifest runs on the Mac, against the Mac's SDK, whatever the project builds
        // for: the SDK is the loader's machine setting by path, with its fingerprint beside
        // it (B-47), and ProjectDescription's compile and link are told the Mac's SDK and the
        // Mac's own triple, the architecture being the machine's.
        let writer = MachineFileWriter(command: "semel-swift prepare")
        let sdkKeys: Set<String> = [sdkPathSettingKey, sdkFingerprintMachineSettingKey]
        ToolNamespaceRegistry.register(.init(namespace: TuistManifestLoaderConfiguration.settingNamespace,
                                             toolName: "swift",
                                             machineSettingKeys: sdkKeys,
                                             machineSettings: { _ in hostSDKSettings() },
                                             machineFileWriter: writer))
        let hostKeys: Set<String> = ["sdk", "target", sdkFingerprintMachineSettingKey]
        for namespace in [TuistProjectConverter.descriptionCompilerNamespace, TuistProjectConverter.descriptionLinkerNamespace] {
            ToolNamespaceRegistry.register(.init(namespace: namespace,
                                                 toolName: "swiftc",
                                                 machineSettingKeys: hostKeys,
                                                 machineSettings: { _ in hostCompileSettings() },
                                                 machineFileWriter: writer))
        }
    }

    /// The Mac's SDK by path and its fingerprint, as `xcrun` answers; empty when it has none.
    static func hostSDKSettings() -> [String: String] {
        guard let path = hostSDKPath else {
            return [:]
        }
        var settings = [sdkPathSettingKey: path]
        settings[sdkFingerprintMachineSettingKey] = sdkFingerprint(ofSDKAtPath: path)
        return settings
    }

    /// What `SwiftCompiler` and `SwiftLinker` are told to build ProjectDescription for the
    /// Mac: the SDK by name, the triple, and the SDK's fingerprint.
    static func hostCompileSettings() -> [String: String] {
        var settings = ["sdk": "macosx", "target": hostTriple]
        settings[sdkFingerprintMachineSettingKey] = hostSDKPath.flatMap(sdkFingerprint(ofSDKAtPath:))
        return settings
    }

    /// The Mac's triple, at the deployment target Semel itself requires: the library is
    /// loaded by a run on this machine, never shipped.
    static var hostTriple: String {
        #if arch(arm64)
        return "arm64-apple-macosx13.0"
        #else
        return "x86_64-apple-macosx13.0"
        #endif
    }

    static var hostSDKPath: String? {
        MachineQuery.output(of: "/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}
