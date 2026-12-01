//
//  ProvisioningProfilesTests.swift
//  SemelApple
//
//  Choosing the profile each bundle of a device build embeds and the certificate that
//  signs them, as Xcode's automatic signing chooses (B-172).

import Foundation
import XCTest
@testable import SemelApple

final class ProvisioningProfilesTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let development = ProvisioningProfiles.Identity(fingerprint: String(repeating: "A", count: 40),
                                                            name: "Apple Development: Someone (PERSON)", keychain: "login")
    private let distribution = ProvisioningProfiles.Identity(fingerprint: String(repeating: "B", count: 40),
                                                             name: "Apple Distribution: Someone (TEAM)", keychain: "login")
    private let application = ProvisioningProfiles.Bundle(target: "App", bundleIdentifier: "com.example.app", team: "TEAM")
    private let extensionBundle = ProvisioningProfiles.Bundle(target: "Service", bundleIdentifier: "com.example.app.Service",
                                                              team: "TEAM")

    private func profile(_ name: String, identifier: String, team: String = "TEAM", expiresIn days: Double = 100,
                         isDevelopment: Bool = true, certificates: Set<String>? = nil) -> ProvisioningProfiles.Profile {
        ProvisioningProfiles.Profile(name: name, applicationIdentifier: identifier, teams: [team],
                                     expiration: now.addingTimeInterval(days * 86_400), isDevelopment: isDevelopment,
                                     certificates: certificates ?? [development.fingerprint])
    }

    /// Each bundle takes the profile for its own identifier over a wildcard, a development
    /// one, unexpired; the store profile and the expired one are passed over.
    func test_eachBundleTakesItsOwnDevelopmentProfileOverAWildcard() throws {
        let profiles = [
            profile("Wildcard", identifier: "TEAM.*"),
            profile("App store", identifier: "TEAM.com.example.app", isDevelopment: false),
            profile("App expired", identifier: "TEAM.com.example.app", expiresIn: -1),
            profile("App", identifier: "TEAM.com.example.app"),
        ]
        let choice = try ProvisioningProfiles.choose(for: [application, extensionBundle], among: profiles,
                                                     identities: [distribution, development], now: now)

        XCTAssertEqual(choice.profiles, ["com.example.app": 3, "com.example.app.Service": 0])
        XCTAssertEqual(choice.identity, development)
    }

    /// Of two wildcards the longer is nearer the bundle; another team's profile, or one
    /// for an identifier the bundle's does not complete, is not the bundle's at all.
    func test_aLongerWildcardIsNearerAndAnotherTeamsIsNotTheBundles() throws {
        let profiles = [
            profile("Everything", identifier: "TEAM.*"),
            profile("Example", identifier: "TEAM.com.example.*"),
            profile("Other team", identifier: "OTHER.com.example.app", team: "OTHER"),
            profile("Other app", identifier: "TEAM.com.example.application"),
        ]
        let choice = try ProvisioningProfiles.choose(for: [application], among: profiles, identities: [development], now: now)

        XCTAssertEqual(choice.profiles, ["com.example.app": 1])
    }

    /// A profile for a certificate the keychain does not hold signs nothing here, and no
    /// profile is a failure that says what to do.
    func test_noProfileForACertificateHereIsAFailure() {
        let profiles = [profile("App", identifier: "TEAM.com.example.app", certificates: ["C"])]

        XCTAssertThrowsError(try ProvisioningProfiles.choose(for: [application], among: profiles, identities: [development],
                                                             now: now)) { error in
            XCTAssertTrue("\(error)".contains("no development provisioning profile for com.example.app (team TEAM)"), "\(error)")
        }
    }

    /// The property list inside the signed envelope is read from between its markers.
    func test_readsAProfileFromInsideItsEnvelope() throws {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
            <key>Name</key><string>App</string>
            <key>TeamIdentifier</key><array><string>TEAM</string></array>
            <key>ExpirationDate</key><date>2027-10-30T01:38:25Z</date>
            <key>DeveloperCertificates</key><array><data>AAEC</data></array>
            <key>Entitlements</key><dict>
            <key>application-identifier</key><string>TEAM.com.example.app</string>
            <key>get-task-allow</key><true/>
            </dict></dict></plist>
            """
        var data = Data([0x30, 0x80, 0x06])
        data.append(Data(plist.utf8))
        data.append(Data([0xA0, 0x82]))

        let read = try XCTUnwrap(ProvisioningProfiles.Profile(contentsOf: data))
        XCTAssertEqual(read.name, "App")
        XCTAssertEqual(read.applicationIdentifier, "TEAM.com.example.app")
        XCTAssertEqual(read.teams, ["TEAM"])
        XCTAssertTrue(read.isDevelopment)
        XCTAssertEqual(read.certificates, [ProvisioningProfiles.fingerprint(of: Data([0, 1, 2]))])
        XCTAssertNil(ProvisioningProfiles.Profile(contentsOf: Data("not a profile".utf8)))
    }

    func test_readsTheIdentitiesSecurityLists() {
        let output = """
              1) 010A7D1ABEE45829112205F59447A8F4218D220F "Apple Development: Someone (PERSON)"
              2) 0106174DF995E52CDE402AC14946F0AA1CFAE29C "Apple Distribution: Someone (TEAM)"
                 2 valid identities found
            """

        XCTAssertEqual(ProvisioningProfiles.identities(inFindIdentityOutput: output, keychain: "login"), [
            .init(fingerprint: "010A7D1ABEE45829112205F59447A8F4218D220F", name: "Apple Development: Someone (PERSON)", keychain: "login"),
            .init(fingerprint: "0106174DF995E52CDE402AC14946F0AA1CFAE29C", name: "Apple Distribution: Someone (TEAM)", keychain: "login"),
        ])
    }
}
