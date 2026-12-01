//
//  Signing.swift
//  semel-swift
//
//  What `prepare --platform ios` does for signing (B-172): it reads the provisioning
//  profiles Xcode has downloaded and the certificates the keychain can sign with, chooses
//  as Xcode's automatic signing does (`ProvisioningProfiles.choose`), copies each bundle's
//  profile into `Dependencies/ProvisioningProfiles`, where the converter names it, and
//  writes the certificate's SHA-1 into the machine file as `apple.codeSigner.identity`.
//  Both are this machine's and this account's, so neither is checked in.

import Foundation
import SemelApple
import SemelNodeKit

/// The profiles and identities a machine has.
public struct SigningMaterial {
    public var profiles: [(data: Data, profile: ProvisioningProfiles.Profile)]
    public var identities: [ProvisioningProfiles.Identity]

    public init(profiles: [(data: Data, profile: ProvisioningProfiles.Profile)], identities: [ProvisioningProfiles.Identity]) {
        self.profiles   = profiles
        self.identities = identities
    }

    /// Where Xcode keeps the profiles it downloads: its own folder since Xcode 16, and the
    /// older one, which other tools still fill.
    static let profileFolders = ["Library/Developer/Xcode/UserData/Provisioning Profiles",
                                 "Library/MobileDevice/Provisioning Profiles"]

    /// This machine's: every profile in those folders that reads as one, and every valid
    /// code-signing identity `security find-identity` lists in the user's keychains.
    public static func fromMachine() throws -> SigningMaterial {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var profiles: [(data: Data, profile: ProvisioningProfiles.Profile)] = []
        for folder in profileFolders.map({ home.appendingPathComponent($0, isDirectory: true) }) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "mobileprovision" {
                guard let data = try? Data(contentsOf: file), let profile = ProvisioningProfiles.Profile(contentsOf: data) else {
                    continue
                }
                profiles.append((data, profile))
            }
        }
        let keychains = ProvisioningProfiles.keychains(
            inListOutput: MachineQuery.output(of: "/usr/bin/security", ["list-keychains", "-d", "user"]) ?? "")
        let identities = keychains.flatMap { keychain in
            ProvisioningProfiles.identities(
                inFindIdentityOutput: MachineQuery.output(of: "/usr/bin/security", ["find-identity", "-v", "-p", "codesigning", keychain]) ?? "",
                keychain: keychain)
        }
        return SigningMaterial(profiles: profiles, identities: identities)
    }
}

/// What prepare chose to sign a device build with, for its report.
public struct Signing: Equatable {
    /// The certificate's SHA-1.
    public var identity: String
    public var identityName: String
    /// The keychain that holds it.
    public var keychain: String
    /// Each bundle identifier, the name of the profile it embeds, and where it was copied.
    public var profiles: [Placed]

    public struct Placed: Equatable {
        public var bundleIdentifier: String
        public var profileName: String
        public var file: URL
    }

    /// One line per choice, as prepare prints them.
    public var lines: [String] {
        ["Signing: \(identityName) (\(identity))"]
            + profiles.map { "  \($0.bundleIdentifier): profile \"\($0.profileName)\" at \($0.file.path)" }
    }
}

extension Preparation {

    /// Chooses the certificate and each bundle's profile and copies the profiles into the
    /// folder's `Dependencies/ProvisioningProfiles`, which holds those and nothing else: a
    /// profile left from an earlier choice is removed.
    static func placeProfiles(for bundles: [ProvisioningProfiles.Bundle], from material: SigningMaterial,
                              into folder: URL) throws -> Signing {
        let choice = try ProvisioningProfiles.choose(for: bundles, among: material.profiles.map(\.profile),
                                                     identities: material.identities, now: Date())
        let destination = folder.appendingPathComponent(ProvisioningProfiles.folder, isDirectory: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var placed: [Signing.Placed] = []
        for bundle in bundles {
            guard let index = choice.profiles[bundle.bundleIdentifier] else {
                continue
            }
            let file = folder.appendingPathComponent(ProvisioningProfiles.path(forBundleIdentifier: bundle.bundleIdentifier))
            try material.profiles[index].data.write(to: file)
            placed.append(.init(bundleIdentifier: bundle.bundleIdentifier, profileName: material.profiles[index].profile.name, file: file))
        }
        return Signing(identity: choice.identity.fingerprint, identityName: choice.identity.name,
                       keychain: choice.identity.keychain, profiles: placed)
    }
}

extension ToolNamespace {

    /// The code signer's namespace with the certificate and its keychain among its machine
    /// settings; any other namespace as it is.
    func adding(_ signing: Signing) -> ToolNamespace {
        guard namespace == SemelApple.codeSignerNamespace else {
            return self
        }
        let settings = machineSettings
        return ToolNamespace(namespace: namespace, toolName: toolName, machineSettingKeys: machineSettingKeys,
                             machineSettings: { platform in
                                 settings(platform).merging(["identity": signing.identity, "keychain": signing.keychain]) { _, chosen in chosen }
                             },
                             machineFileWriter: machineFileWriter)
    }
}
