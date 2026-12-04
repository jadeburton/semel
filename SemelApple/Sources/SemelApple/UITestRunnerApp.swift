//
//  UITestRunnerApp.swift
//  SemelApple
//
//  The application a UI-test bundle runs in. A UI test drives the application it tests from
//  another process, so its bundle is not loaded into that application, as a unit-test
//  bundle is, but into a runner of its own: the platform's `XCTRunner.app`, which Xcode
//  copies for each UI-test target as `<Bundle>-Runner.app`, its executable and name
//  changed to that, its identifier `<the bundle's>.xctrunner`, its device families the
//  target's, with the test bundle under its `PlugIns/`.
//
//  This node makes the runner's own files — the executable, the Info.plist, the PkgInfo —
//  from the platform's runner; the emitter lays the test bundle beside them. On the
//  simulator the platform's executable runs as it is: a simulator bundle is not signed.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

struct UITestRunnerAppConfiguration {
    let toolDescriptor: ToolDescriptor
    /// `AppUITests-Runner`: the executable's name and the bundle's.
    let name: String
    /// `<the test bundle's identifier>.xctrunner`.
    let bundleIdentifier: String
    /// `UIDeviceFamily`, as the test target's `TARGETED_DEVICE_FAMILY` gives it: `1,2`.
    let deviceFamilies: [Int]

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
        guard let name = properties["name"], !name.isEmpty, !name.contains("/") else {
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).name", value: properties["name"] ?? "",
                                                    accepted: ["the runner's name, AppUITests-Runner"])
        }
        guard let bundleIdentifier = properties["bundleIdentifier"], !bundleIdentifier.isEmpty else {
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).bundleIdentifier", value: "",
                                                    accepted: ["the runner's bundle identifier"])
        }
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        deviceFamilies = (properties["deviceFamilies"] ?? "").split(separator: ",").compactMap { Int($0) }
    }

    /// Pinned, like every Apple platform node's: under `apple.`.
    static let settingNamespace = "apple.uiTestRunner"
}

/// The runner application's own files, for a UI-test bundle.
public struct UITestRunnerApp: Node {
    public static let kind: UInt = 58
    public static let implementationVersion = 1

    static let configuration = "configuration"
    static let executable = "executable"
    static let infoPlist = "infoPlist"
    static let pkgInfo = "pkgInfo"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration)],
        outputPorts: [executable, infoPlist, pkgInfo]
    )

    /// The platform's runner: its executable's bytes, and its Info.plist's and PkgInfo's,
    /// which the tool's fingerprint covers (`AppleToolDiscovery.runnerFingerprint`).
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        nil
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try UITestRunnerAppConfiguration(properties: [String: String](plainText: configurationText))
        let subject = ErrorDocument.Subject.product(path: "\(configuration.name).app")

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace: UITestRunnerAppConfiguration.settingNamespace)
        // The runner is files to copy, not a program to run here: read from where the
        // platform keeps it, which only a tool on this machine has.
        guard let local = tool as? LocalFileSystemTool else {
            let error = try ErrorDocument.tool(text: "the UI-test runner is read from this machine's platform, and this tool is not on it",
                                               tool: "XCTRunner", status: 1, subject: subject).published()
            return .init(outputValues: [Self.executable: error, Self.infoPlist: error, Self.pkgInfo: error], inputWireSpecs: [:])
        }
        let folder = URL(fileURLWithPath: local.toolPath).deletingLastPathComponent()
        let executable = try Data(contentsOf: URL(fileURLWithPath: local.toolPath))
        let template = try Data(contentsOf: folder.appendingPathComponent("Info.plist"))
        let pkgInfo = try Data(contentsOf: folder.appendingPathComponent("PkgInfo"))

        return .init(outputValues: [Self.executable: .value(try executable.intern()),
                                    Self.infoPlist:  .value(try Self.infoPlist(from: template, configuration: configuration).intern()),
                                    Self.pkgInfo:    .value(try pkgInfo.intern())],
                     inputWireSpecs: [:])
    }

    /// The platform's plist with what Xcode fills in: the name, the executable and the
    /// identifier its build settings leave as `$(WRAPPEDPRODUCTNAME)` and
    /// `$(WRAPPEDPRODUCTBUNDLEIDENTIFIER)`, and the device families the target builds for.
    /// XML, as Xcode writes it, whose dictionaries are written in key order.
    static func infoPlist(from template: Data, configuration: UITestRunnerAppConfiguration) throws -> Data {
        guard var plist = try PropertyListSerialization.propertyList(from: template, format: nil) as? [String: Any] else {
            throw ErrorCondition.settingNotAccepted(key: "XCTRunner.app/Info.plist", value: "not a dictionary", accepted: ["a plist dictionary"])
        }
        plist["CFBundleExecutable"] = configuration.name
        plist["CFBundleName"] = configuration.name
        plist["CFBundleIdentifier"] = configuration.bundleIdentifier
        if !configuration.deviceFamilies.isEmpty {
            plist["UIDeviceFamily"] = configuration.deviceFamilies
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}
