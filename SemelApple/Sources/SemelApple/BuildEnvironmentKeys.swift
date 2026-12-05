//
//  BuildEnvironmentKeys.swift
//  SemelApple
//
//  The keys Xcode writes into every bundle's Info.plist to say what built it: the SDK
//  (`DTSDKName`, `DTSDKBuild`), the platform (`DTPlatformVersion`, `DTPlatformBuild`), the
//  Xcode (`DTXcode`, `DTXcodeBuild`), the compiler (`DTCompiler`) and the Mac's system
//  (`BuildMachineOSBuild`). App Store Connect reads them: an archive whose bundles lack
//  them is refused at export, "Your app was built with an SDK or version of Xcode that
//  isn't supported".
//
//  They are facts about the machine, so they come as Semel's machine facts come: `prepare`
//  writes them into the machine file under this node's namespace, and the node turns its
//  configuration into a partial plist that a bundle's `InfoPlistBuilder` merges, as Xcode's
//  processing adds them over a target's own file. No tool runs and nothing is read here:
//  the configuration is all the node knows, and it keys the node.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

struct BuildEnvironmentKeysConfiguration {
    let toolDescriptor: ToolDescriptor
    /// `iphoneos`: the SDK's name, with its version the `DTSDKName` Xcode writes.
    let sdk: String
    /// `27.2`: the SDK's version, which Xcode writes as the platform's too.
    let sdkVersion: String
    /// `24B8118`: the SDK's build, `DTSDKBuild` and `DTPlatformBuild` both.
    let sdkBuild: String
    /// `26B123`: the build of the Mac's system.
    let hostOSBuild: String

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        sdk = required.value(Self.sdkKey)
        sdkVersion = required.value(Self.sdkVersionKey)
        sdkBuild = required.value(Self.sdkBuildKey)
        hostOSBuild = required.value(HostOperatingSystem.buildMachineSettingKey)
        try required.check()
    }

    /// Pinned, like every Apple platform node's: under `apple.`.
    static let settingNamespace = "apple.buildEnvironment"
    /// The machine settings `prepare` writes, besides the system's build.
    static let sdkKey = "sdk"
    static let sdkVersionKey = "sdkVersion"
    static let sdkBuildKey = "sdkBuild"
    static let machineSettingKeys: Set<String> = [sdkKey, sdkVersionKey, sdkBuildKey, HostOperatingSystem.buildMachineSettingKey]
}

/// A partial Info.plist of the keys that say what built a bundle.
public struct BuildEnvironmentKeys: Node {
    public static let kind: UInt = 59
    public static let implementationVersion = 1

    static let configuration = "configuration"
    static let output = "plist"

    /// What Xcode names the compiler with, whatever its version.
    static let compiler = "com.apple.compilers.llvm.clang.1_0"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration)],
        outputPorts: [output]
    )

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        nil
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try BuildEnvironmentKeysConfiguration(properties: [String: String](plainText: configurationText))
        guard let xcode = Self.xcode(fromToolVersion: configuration.toolDescriptor.version) else {
            throw ErrorCondition.settingNotAccepted(key: "\(BuildEnvironmentKeysConfiguration.settingNamespace).toolDescriptor.version",
                                                    value: configuration.toolDescriptor.version,
                                                    accepted: ["what `xcodebuild -version` says, Xcode 26.6 (17F113)"])
        }
        let data = try PropertyListSerialization.data(fromPropertyList: Self.keys(configuration: configuration, xcode: xcode),
                                                      format: .xml, options: 0)
        return .init(outputValues: [Self.output: .value(try data.intern())], inputWireSpecs: [:])
    }

    static func keys(configuration: BuildEnvironmentKeysConfiguration, xcode: (version: String, build: String)) -> [String: Any] {
        ["BuildMachineOSBuild": configuration.hostOSBuild,
         "DTCompiler":          compiler,
         "DTPlatformBuild":     configuration.sdkBuild,
         "DTPlatformVersion":   configuration.sdkVersion,
         "DTSDKBuild":          configuration.sdkBuild,
         "DTSDKName":           configuration.sdk + configuration.sdkVersion,
         "DTXcode":             xcode.version,
         "DTXcodeBuild":        xcode.build]
    }

    /// `Xcode 27.2 (27B52)`, the tool's version as discovery renders it, as Xcode writes it
    /// into a plist: `2720` and `27B52`. The version is four digits, the major one's two and
    /// the minor and the update one each — `26.6` is `2660`, `16.4.1` is `1641`, `9.4` is
    /// `0940`. Nil for a version that says no build, or not in that form.
    static func xcode(fromToolVersion version: String) -> (version: String, build: String)? {
        guard version.hasPrefix("Xcode "), let open = version.firstIndex(of: "("), version.hasSuffix(")") else {
            return nil
        }
        let number = version[version.index(version.startIndex, offsetBy: "Xcode ".count)..<open].trimmingCharacters(in: .whitespaces)
        let build = String(version[version.index(after: open)..<version.index(before: version.endIndex)])
        let parts = number.split(separator: ".").map { Int($0) }
        guard !build.isEmpty, (1...3).contains(parts.count), let major = parts[0], major < 100,
              parts.dropFirst().allSatisfy({ $0.map { (0...9).contains($0) } ?? false }) else {
            return nil
        }
        let minor = parts.count > 1 ? parts[1] ?? 0 : 0
        let update = parts.count > 2 ? parts[2] ?? 0 : 0
        return (String(format: "%02d%d%d", major, minor, update), build)
    }
}
