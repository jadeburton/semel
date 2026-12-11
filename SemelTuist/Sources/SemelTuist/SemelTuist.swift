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
        // it (B-47). ProjectDescription's compile and link read the host build's own
        // namespace, which SemelSwift declares (`HostBuild`).
        let writer = MachineFileWriter(command: "semel-swift prepare")
        let sdkKeys: Set<String> = [sdkPathSettingKey, sdkFingerprintMachineSettingKey]
        ToolNamespaceRegistry.register(.init(namespace: TuistManifestLoaderConfiguration.settingNamespace,
                                             toolName: "swift",
                                             machineSettingKeys: sdkKeys,
                                             machineSettings: { _ in hostSDKSettings() },
                                             machineFileWriter: writer))
    }

    /// The Mac's SDK by path and its fingerprint, as `xcrun` answers; empty when it has none.
    static func hostSDKSettings() -> [String: String] {
        guard let path = HostBuild.sdkPath else {
            return [:]
        }
        var settings = [sdkPathSettingKey: path]
        settings[sdkFingerprintMachineSettingKey] = sdkFingerprint(ofSDKAtPath: path)
        return settings
    }
}
