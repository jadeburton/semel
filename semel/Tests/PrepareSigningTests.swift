//
//  PrepareSigningTests.swift
//  SemelCLITests
//

import Foundation
import SemelApple
import SemelNodeKit
@testable import SemelSwiftTool
import XCTest

/// B-172. For a device build `prepare` copies each bundle's provisioning profile where the
/// converter names it, and writes the certificate and its keychain into the code signer's
/// machine settings.
final class PrepareSigningTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-swift-prepare-signing-tests/\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private let identity = ProvisioningProfiles.Identity(fingerprint: String(repeating: "A", count: 40),
                                                         name: "Apple Development: Someone (PERSON)", keychain: "/Keychains/login")

    private func profile(_ identifier: String) -> ProvisioningProfiles.Profile {
        ProvisioningProfiles.Profile(name: identifier, applicationIdentifier: "TEAM.\(identifier)", teams: ["TEAM"],
                                     expiration: Date().addingTimeInterval(86_400), isDevelopment: true,
                                     certificates: [identity.fingerprint])
    }

    /// Each bundle's profile lands under its identifier, and one left from an earlier
    /// choice goes.
    func test_placesEachBundlesProfileAndNothingElse() throws {
        let stale = root.appendingPathComponent(ProvisioningProfiles.path(forBundleIdentifier: "com.example.old"))
        try FileManager.default.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: stale)
        let material = SigningMaterial(profiles: [(Data("app".utf8), profile("com.example.app")),
                                                  (Data("service".utf8), profile("com.example.app.Service"))],
                                       identities: [identity])
        let bundles = [ProvisioningProfiles.Bundle(target: "App", bundleIdentifier: "com.example.app", team: "TEAM"),
                       ProvisioningProfiles.Bundle(target: "Service", bundleIdentifier: "com.example.app.Service", team: "TEAM")]

        let signing = try Preparation.placeProfiles(for: bundles, from: material, into: root)

        XCTAssertEqual(signing.identity, identity.fingerprint)
        XCTAssertEqual(signing.keychain, "/Keychains/login")
        let folder = root.appendingPathComponent(ProvisioningProfiles.folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["com.example.app.Service.mobileprovision", "com.example.app.mobileprovision"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("com.example.app.mobileprovision")), Data("app".utf8))
    }

    /// The certificate and its keychain join the code signer's machine settings, and no
    /// other namespace's.
    func test_theCertificateJoinsTheCodeSignersMachineSettings() {
        let signing = Signing(identity: identity.fingerprint, identityName: identity.name, keychain: "/Keychains/login", profiles: [])
        let signer = ToolNamespace(namespace: SemelApple.codeSignerNamespace, toolName: "codesign",
                                   machineSettings: { _ in ["codesignAllocatePath": "/allocate"] }).adding(signing)
        let other = ToolNamespace(namespace: "swift.compiler", toolName: "swiftc",
                                  machineSettings: { _ in ["sdkPath": "/sdk"] }).adding(signing)

        XCTAssertEqual(signer.machineSettings(.ios), ["codesignAllocatePath": "/allocate", "identity": identity.fingerprint,
                                                      "keychain": "/Keychains/login"])
        XCTAssertEqual(other.machineSettings(.ios), ["sdkPath": "/sdk"])
    }
}
