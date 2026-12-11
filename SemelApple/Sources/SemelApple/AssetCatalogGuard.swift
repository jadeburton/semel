//
//  AssetCatalogGuard.swift
//  SemelApple
//
//  The check that a canonical `Assets.car` is still the catalog actool wrote, made by the
//  reader Apple ships rather than by ours: `assetutil --info` over both files, compared
//  with the fields the canonicaliser changes taken out. What is left must be equal — every
//  catalog fact, every rendition's name, type, size, appearance, scale, idiom and digest —
//  and a canonical file assetutil cannot read is a failure too. Either fails the build
//  (B-89): a node that cannot show its canonical form is the catalog publishes nothing.
//
//  What is taken out, and why each is safe to take out:
//
//  - The catalog's `Timestamp`. The header's own timestamp is zero, so assetutil prints the
//    file's modification time, which says when the file was laid out, not what is in it.
//  - A renamed rendition's `RenditionName`, mapped through the renames rather than dropped.
//  - Each rendition's `SHA1Digest` — a SHA-256 of the rendition's bytes, whatever the key
//    says — mapped through the digests the canonicaliser computed of each rendition before
//    and after. Mapped rather than dropped, so a rendition whose bytes the reader sees
//    differently from what was written fails.
//
//  The facet part an icon's facet names is not in assetutil's report at all; the
//  canonicaliser's own round trip is what checks it.
//
//  A catalog assembled from several compiles' renditions (`AssetCatalogAgreement`) is
//  checked by the same reader against those compiles: each of its entries must read as at
//  least two of theirs do.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// Why the canonical `Assets.car` is not shown to read as the one actool wrote, by case.
enum AssetCatalogGuardError: Error, Equatable, ErrorConditionConvertible {
    /// `assetutil` failed on one of the two catalogs: what it printed.
    case unreadable(copy: AssetCatalogProblem.Copy, output: String)
    /// `assetutil` succeeded on one and printed no catalog: the start of what it printed.
    case printedNoCatalog(copy: AssetCatalogProblem.Copy, output: String)
    case entryCountDiffers(original: Int, canonical: Int)
    case entriesDiffer([String])

    var errorCondition: ErrorCondition {
        switch self {
        case .unreadable(let copy, let output):
            return .assetCatalogNotCanonical(problem: .unreadableByAssetutil(copy: copy, output: output))
        case .printedNoCatalog(let copy, let output):
            return .assetCatalogNotCanonical(problem: .printedNoCatalog(copy: copy, output: output))
        case .entryCountDiffers(let original, let canonical):
            return .assetCatalogNotCanonical(problem: .entryCountDiffers(actools: original, canonical: canonical))
        case .entriesDiffer(let differences):
            return .assetCatalogNotCanonical(problem: .entriesDiffer(differences: differences))
        }
    }
}

struct AssetCatalogGuard {
    let assetutil: ToolRunner

    static let catalogFile = "Assets.car"
    static let timestampKey = "Timestamp"
    static let renditionNameKey = "RenditionName"
    static let digestKey = "SHA1Digest"
    /// How many differences a failure lists before it stops.
    static let differencesShown = 10

    /// Returns the canonical file's report without its timestamp, which is how two compiles'
    /// catalogs are compared entry by entry (`checkAgreed`).
    @discardableResult
    func check(originalHash: DataObjectHash, canonicalHash: DataObjectHash, canonical: CanonicalAssetCatalog) throws -> [NSDictionary] {
        let original  = try report(of: originalHash, copy: .actools)
        let rewritten = try report(of: canonicalHash, copy: .canonical)
        guard original.count == rewritten.count else {
            throw AssetCatalogGuardError.entryCountDiffers(original: original.count, canonical: rewritten.count)
        }

        var differences: [String] = []
        for (position, (originalEntry, canonicalEntry)) in zip(original, rewritten).enumerated() {
            let expected = Self.expected(originalEntry, isCatalog: position == 0, canonical: canonical)
            let actual   = Self.expected(canonicalEntry, isCatalog: position == 0, canonical: nil)
            guard !(expected as NSDictionary).isEqual(to: actual) else {
                continue
            }
            let label = (originalEntry["Name"] as? String).map { "'\($0)'" } ?? "the catalog"
            let named = Set(expected.keys).union(actual.keys).sorted().compactMap { key -> String? in
                let expectedValue = expected[key].map { "\($0)" } ?? "nothing"
                let actualValue   = actual[key].map { "\($0)" } ?? "nothing"
                guard expectedValue != actualValue else {
                    return nil
                }
                return "entry \(position) (\(label)): \(key) is \(actualValue), where \(expectedValue) was expected"
            }
            differences += named.isEmpty ? ["entry \(position) (\(label)) differs"] : named
        }
        guard differences.isEmpty else {
            let shown = Array(differences.prefix(Self.differencesShown))
            let more  = differences.count > shown.count ? ["and \(differences.count - shown.count) more"] : []
            throw AssetCatalogGuardError.entriesDiffer(shown + more)
        }
        return Self.withoutTimestamp(rewritten)
    }

    /// A catalog assembled from the renditions several compiles agreed on
    /// (`AssetCatalogAgreement`) must read, entry by entry, as at least two of those
    /// compiles' canonical catalogs read: `reports` as `check` returned them. An entry is
    /// looked for anywhere in a report, since nothing says assetutil lists renditions in an
    /// order that does not follow their bytes.
    func checkAgreed(hash: DataObjectHash, reports: [[NSDictionary]]) throws {
        let assembled = Self.withoutTimestamp(try report(of: hash, copy: .canonical))
        let expected  = reports.first?.count ?? 0
        guard assembled.count == expected else {
            throw AssetCatalogGuardError.entryCountDiffers(original: expected, canonical: assembled.count)
        }
        let readings = reports.map { Set($0.compactMap(Self.reading)) }
        var differences: [String] = []
        for (position, entry) in assembled.enumerated() {
            let reading  = Self.reading(entry)
            let agreeing = readings.filter { reading.map($0.contains) ?? false }.count
            guard agreeing < 2 else {
                continue
            }
            let label = (entry["Name"] as? String).map { "'\($0)'" } ?? "the catalog"
            differences.append("entry \(position) (\(label)) reads as no two compiles read it")
        }
        guard differences.isEmpty else {
            let shown = Array(differences.prefix(Self.differencesShown))
            let more  = differences.count > shown.count ? ["and \(differences.count - shown.count) more"] : []
            throw AssetCatalogGuardError.entriesDiffer(shown + more)
        }
    }

    private static func withoutTimestamp(_ report: [[String: Any]]) -> [NSDictionary] {
        report.enumerated().map { position, entry in expected(entry, isCatalog: position == 0, canonical: nil) as NSDictionary }
    }

    /// An entry as its JSON with sorted keys, which is what two readings are compared by in a
    /// set: an `NSDictionary` hashes as its count, which would make every lookup a scan.
    private static func reading(_ entry: NSDictionary) -> Data? {
        try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
    }

    /// An entry as the canonical file should report it: the catalog without its timestamp;
    /// a rendition of the original with its name and digest carried through the
    /// canonicaliser's maps. `canonical` is nil for an entry already from the canonical file.
    private static func expected(_ entry: [String: Any], isCatalog: Bool, canonical: CanonicalAssetCatalog?) -> [String: Any] {
        var entry = entry
        if isCatalog {
            entry[timestampKey] = nil
        }
        guard let canonical else {
            return entry
        }
        if let name = entry[renditionNameKey] as? String, let renamed = canonical.renamedRenditions[name] {
            entry[renditionNameKey] = renamed
        }
        if let digest = entry[digestKey] as? String, let mapped = canonical.renditionDigests[digest] {
            entry[digestKey] = mapped
        }
        return entry
    }

    /// `assetutil --info` over one stored file, in a sandbox of its own: a JSON array, the
    /// catalog first and one entry per rendition after it.
    private func report(of hash: DataObjectHash, copy: AssetCatalogProblem.Copy) throws -> [[String: Any]] {
        let result = try assetutil.execute(arguments: ["--info", Self.catalogFile],
                                           environment: [:],
                                           inputFiles: [FileNameAndContent(filePath: Self.catalogFile, hash: hash)],
                                           expectedOutputFileNames: [])
        guard result.exitCode == 0 else {
            throw AssetCatalogGuardError.unreadable(copy: copy, output: result.printedOutput)
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(result.infoOutput.utf8)),
              let entries = parsed as? [[String: Any]], !entries.isEmpty else {
            let printed = String(result.infoOutput.prefix(200))
            throw AssetCatalogGuardError.printedNoCatalog(copy: copy, output: printed)
        }
        return entries
    }
}
