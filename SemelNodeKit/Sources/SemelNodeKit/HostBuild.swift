//
//  HostBuild.swift
//  SemelNodeKit
//
//  What a build makes for the Mac it runs on, whatever platform it builds for: code a
//  tool of the build loads or runs here — Tuist's ProjectDescription, which a manifest's
//  run links, and a project's ProjectDescriptionHelpers with it; a package's macros, which
//  the compiler runs, are the next to come here (TODO). Such code is compiled and linked by
//  the same nodes as the platform's, reading one shared settings namespace of its own,
//  `host.swift`, instead of `swift.compiler` and `swift.linker`, which are the platform's:
//  the project's config never lays the platform's triple over it, and the machine file
//  gives it the Mac's SDK and the Mac's own triple (docs/swift-packages.md, "Building for
//  the Mac").
//
//  The namespace lives here, not with a toolchain, because more than one plugin builds for
//  the host — SemelTuist's manifests now, SemelSwift's macros next — and each names it in
//  the formulas it writes, while SemelSwift, whose nodes read it, declares its machine
//  settings.

import Foundation

public enum HostBuild {

    /// The namespace every Swift compile and link for the host reads: the compiler and the
    /// linker share it, as both run `swiftc` and take the same SDK and triple.
    public static let swiftNamespace = "host.swift"

    /// The prefix of every host namespace, which a project config leaves to the machine file.
    public static let namespacePrefix = "host."

    /// Whether `namespace` is one the host builds read, which the platform's settings must
    /// never be laid over.
    public static func isHostNamespace(_ namespace: String) -> Bool {
        namespace.hasPrefix(namespacePrefix)
    }

    /// The Mac's triple at the deployment target Semel itself requires: what the host builds
    /// make is loaded or run on this machine, never shipped.
    public static var triple: String {
        #if arch(arm64)
        return "arm64-apple-macosx13.0"
        #else
        return "x86_64-apple-macosx13.0"
        #endif
    }

    /// The Mac's SDK by path, as `xcrun` answers; nil when it has none.
    public static var sdkPath: String? {
        MachineQuery.output(of: "/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The machine settings a host build is told: the Mac's SDK by name, the Mac's triple,
    /// and the SDK's fingerprint (B-47).
    public static func machineSettings() -> [String: String] {
        var settings = ["sdk": "macosx", "target": triple]
        settings[sdkFingerprintMachineSettingKey] = sdkPath.flatMap(sdkFingerprint(ofSDKAtPath:))
        return settings
    }

    /// The keys `machineSettings()` writes, which the machine file owns.
    public static let machineSettingKeys: Set<String> = ["sdk", "target", sdkFingerprintMachineSettingKey]
}
