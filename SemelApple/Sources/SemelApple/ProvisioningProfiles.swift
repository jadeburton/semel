//
//  ProvisioningProfiles.swift
//  SemelApple
//
//  The provisioning profiles a build for an iOS device is signed with (B-172): which one
//  each bundle takes, and which certificate signs them all, chosen the way Xcode's
//  automatic signing chooses among the profiles it has downloaded. `semel-swift prepare
//  --platform ios` reads the profiles and the keychain and makes the choice; the converter
//  only names where prepare put each profile, in the root's `Dependencies`, which is the
//  machine's and is not checked in.

import CryptoKit
import Foundation

public enum ProvisioningProfiles {

    /// Where prepare puts the profile a bundle is signed with, relative to the root.
    public static func path(forBundleIdentifier bundleIdentifier: String) -> String {
        "\(folder)/\(bundleIdentifier).mobileprovision"
    }

    public static let folder = "Dependencies/ProvisioningProfiles"

    /// A bundle a build signs: what its profile has to grant.
    public struct Bundle: Equatable {
        public let target: String
        public let bundleIdentifier: String
        public let team: String

        public init(target: String, bundleIdentifier: String, team: String) {
            self.target           = target
            self.bundleIdentifier = bundleIdentifier
            self.team             = team
        }
    }

    /// What a profile says, as far as choosing one goes.
    public struct Profile: Equatable {
        public let name: String
        /// `TEAM.com.example.app`, or a wildcard: `TEAM.*`, `TEAM.com.example.*`.
        public let applicationIdentifier: String
        public let teams: [String]
        public let expiration: Date
        /// A development profile, which lets a debugger attach: what a Debug build is
        /// signed with.
        public let isDevelopment: Bool
        /// The SHA-1 of each certificate the profile allows to sign, uppercase, as
        /// `security find-identity` prints it.
        public let certificates: Set<String>

        public init(name: String, applicationIdentifier: String, teams: [String], expiration: Date,
                    isDevelopment: Bool, certificates: Set<String>) {
            self.name                  = name
            self.applicationIdentifier = applicationIdentifier
            self.teams                 = teams
            self.expiration            = expiration
            self.isDevelopment         = isDevelopment
            self.certificates          = certificates
        }

        /// The profile a `.mobileprovision` file holds, nil when it holds none.
        public init?(contentsOf data: Data) {
            guard let plist = ProvisioningProfiles.propertyList(inProfile: data),
                  let entitlements = plist["Entitlements"] as? [String: Any],
                  let applicationIdentifier = entitlements["application-identifier"] as? String,
                  let expiration = plist["ExpirationDate"] as? Date else {
                return nil
            }
            self.init(name: plist["Name"] as? String ?? "",
                      applicationIdentifier: applicationIdentifier,
                      teams: plist["TeamIdentifier"] as? [String] ?? [],
                      expiration: expiration,
                      isDevelopment: entitlements["get-task-allow"] as? Bool ?? false,
                      certificates: Set((plist["DeveloperCertificates"] as? [Data] ?? []).map(ProvisioningProfiles.fingerprint(of:))))
        }

        /// Whether the profile is for `bundle`: its team, and its identifier the bundle's
        /// or a wildcard the bundle's completes.
        func covers(_ bundle: Bundle) -> Bool {
            let wanted = "\(bundle.team).\(bundle.bundleIdentifier)"
            guard teams.contains(bundle.team) else {
                return false
            }
            guard applicationIdentifier.hasSuffix("*") else {
                return applicationIdentifier == wanted
            }
            return wanted.hasPrefix(applicationIdentifier.dropLast())
        }
    }

    /// A certificate in a keychain that can sign: its SHA-1, its name, and the keychain.
    public struct Identity: Equatable {
        public let fingerprint: String
        public let name: String
        public let keychain: String

        public init(fingerprint: String, name: String, keychain: String) {
            self.fingerprint = fingerprint
            self.name        = name
            self.keychain    = keychain
        }
    }

    /// What prepare signs with: one certificate, and for each bundle identifier the profile
    /// (by its index in the list given) that bundle embeds.
    public struct Choice: Equatable {
        public let identity: Identity
        public let profiles: [String: Int]
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// The profile each bundle is signed with and the one certificate that signs them
    /// all, as Xcode's automatic signing picks them for a development build: a profile for
    /// the bundle's team and identifier, not expired at `now`, a development one, whose
    /// certificates include one in the keychain; an exact identifier before a wildcard, a
    /// longer wildcard before a shorter, then the latest to expire. The certificate is one
    /// every chosen profile allows, an `Apple Development` one first, then by name.
    public static func choose(for bundles: [Bundle], among profiles: [Profile], identities: [Identity],
                              now: Date) throws -> Choice {
        let ordered = identities.sorted { first, second in
            let firstIsDevelopment = first.name.hasPrefix(developmentPrefix)
            let secondIsDevelopment = second.name.hasPrefix(developmentPrefix)
            return firstIsDevelopment != secondIsDevelopment ? firstIsDevelopment : first.name < second.name
        }
        let held = Set(ordered.map(\.fingerprint))
        var chosen: [String: Int] = [:]
        for bundle in bundles {
            let candidates = profiles.indices.filter { index in
                let profile = profiles[index]
                return profile.covers(bundle) && profile.isDevelopment && profile.expiration > now
                    && !profile.certificates.isDisjoint(with: held)
            }
            guard let best = candidates.min(by: { isPreferred(profiles[$0], over: profiles[$1]) }) else {
                throw Failure(description: "no development provisioning profile for \(bundle.bundleIdentifier) (team "
                              + "\(bundle.team.isEmpty ? "not set" : bundle.team)) signed for a certificate in the keychain; "
                              + "open the project in Xcode once so it downloads one, then prepare again")
            }
            chosen[bundle.bundleIdentifier] = best
        }
        let chosenProfiles = bundles.compactMap { chosen[$0.bundleIdentifier] }.map { profiles[$0] }
        guard let identity = ordered.first(where: { identity in
            chosenProfiles.allSatisfy { $0.certificates.contains(identity.fingerprint) }
        }) else {
            throw Failure(description: "no certificate in the keychain is allowed by every chosen profile: "
                          + chosenProfiles.map(\.name).joined(separator: ", "))
        }
        return Choice(identity: identity, profiles: chosen)
    }

    static let developmentPrefix = "Apple Development"

    /// Whether `first` is the better choice: an exact identifier, then the longer pattern,
    /// then the later expiry, then the name, so the choice never rests on the order the
    /// files were listed in.
    static func isPreferred(_ first: Profile, over second: Profile) -> Bool {
        let firstIsExact = !first.applicationIdentifier.hasSuffix("*")
        let secondIsExact = !second.applicationIdentifier.hasSuffix("*")
        guard firstIsExact == secondIsExact else {
            return firstIsExact
        }
        guard first.applicationIdentifier.count == second.applicationIdentifier.count else {
            return first.applicationIdentifier.count > second.applicationIdentifier.count
        }
        guard first.expiration == second.expiration else {
            return first.expiration > second.expiration
        }
        return first.name < second.name
    }

    /// The property list inside a profile's signed envelope, which holds it as plain bytes
    /// from `<?xml` to `</plist>`. Nil when the bytes hold none.
    public static func propertyList(inProfile data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else {
            return nil
        }
        return try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
    }

    /// A certificate's SHA-1, uppercase hexadecimal.
    static func fingerprint(of certificate: Data) -> String {
        Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
    }

    /// The identities `security find-identity -v -p codesigning <keychain>` lists, from its
    /// output: `  1) 2119…6F "Apple Development: Name (ID)"`.
    public static func identities(inFindIdentityOutput output: String, keychain: String) -> [Identity] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, fields[0].hasSuffix(")"),
                  CodeSignerConfiguration.isCertificateFingerprint(String(fields[1])),
                  fields[2].hasPrefix("\""), fields[2].hasSuffix("\"") else {
                return nil
            }
            return Identity(fingerprint: String(fields[1]), name: String(fields[2].dropFirst().dropLast()),
                            keychain: keychain)
        }
    }

    /// The keychains `security list-keychains -d user` lists, from its output: one quoted
    /// path a line.
    public static func keychains(inListOutput output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            let path = line.trimmingCharacters(in: .whitespaces)
            guard path.count > 2, path.hasPrefix("\""), path.hasSuffix("\"") else {
                return nil
            }
            return String(path.dropFirst().dropLast())
        }
    }
}
