//
//  AssetCatalogAgreement.swift
//  SemelApple
//
//  Which of several compiles of one input `AssetCatalogCompiler` publishes, when actool has
//  drawn some of them differently (B-89).
//
//  actool rasterizes every vector image it is given, a PDF or an SVG, into a bitmap per
//  scale, and that drawing is not a function of the image. Measured on Xcode 27.2,
//  2026-12-11, over catalogs of each kind compiled in a fresh folder each time, eight at
//  once beside ten busy processes: PNG, HEIC, color sets with dark appearances, JSON data
//  sets and app icons with alternates never differed in 47 compiles each, while 3 of 47
//  compiles of 25 PDF image sets and 4 of 47 of 25 SVG sets drew an image at one scale
//  differently: a band of rows of that image — in one, 112 of its 25,344 pixels, each off
//  by up to 37 of 255. None of sixteen compiles one at a time on a quiet machine differed.
//  A differently drawn image was never drawn the same way twice, and the rest of the
//  catalog was unchanged: the same renditions under the same keys, with the image's own
//  rendition, or the packed atlas holding it, the only bytes that moved.
//
//  So the chance that a compile draws *some* image differently grows with the number of
//  vector images and with the machine's load. Three hundred vector image sets compiled
//  twelve at once beside sixteen busy processes drew 36 of 48 compiles differently, each
//  in one to five renditions of its 1,394, and in three of eight runs of six compiles no
//  two came out alike as a whole. Each rendition, though, is drawn alike by almost every
//  compile. What is agreed is therefore decided rendition by rendition: compiles are
//  grouped by everything but their renditions' bytes, and the catalog published is the
//  group's, with each rendition the drawing at least two of the group's compiles made, and
//  more of them than made any other. In those same eight runs that agreed within three
//  compiles every time, on one file, byte for byte. That drawing is the one actool
//  repeats, so the result is the same whichever compiles happened to differ, and it is
//  never a mixture of two layouts: a rendition is only ever taken from a compile whose
//  catalog is laid out as the others'. `assetutil` then reads the assembled file, and
//  every entry must read as at least two of the compiles read it, or nothing is published.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - A compile

/// One compile of the catalogs, put in canonical form and read for comparing with others.
struct AssetCatalogCompile {
    /// The run, whose partial Info.plist and logs are published if this compile is chosen.
    let result: SimplifiedToolExecuteResult
    /// What actool wrote, with `Assets.car` in canonical form.
    let entries: [TreeManifestEntry]
    /// The canonical `Assets.car`, read rendition by rendition; nil if actool wrote none.
    let catalog: Catalog?

    /// Every output but `Assets.car`: the icon images.
    var otherEntries: [TreeManifestEntry] {
        entries.filter { $0.path != AssetCatalogGuard.catalogFile }
    }

    var partialInfoPlist: DataObjectHash? {
        result.outputFiles[AssetCatalogCompiler.partialInfoPlistFile]
    }

    /// Whether the two compiles differ only in their renditions' bytes, if at all.
    func sharesFrame(with other: AssetCatalogCompile) -> Bool {
        otherEntries == other.otherEntries && partialInfoPlist == other.partialInfoPlist && catalog?.frame == other.catalog?.frame
    }

    struct Catalog {
        let store: BOMStore
        let mode: UInt16
        /// Each rendition's key and its value's block, in the order of `RENDITIONS`.
        let renditionKeys: [[UInt8]]
        let renditionBlocks: [UInt32]
        /// Each rendition's SHA-256, by which renditions are compared.
        let renditionDigests: [String]
        /// The catalog with every rendition's value taken out: what two compiles must
        /// share for their renditions to be compared one by one.
        let frame: [BOMStore.LogicalVariable]
        /// `assetutil --info` of the canonical file, as `AssetCatalogGuard.check` returns it.
        let report: [NSDictionary]

        init(bytes: [UInt8], mode: UInt16, report: [NSDictionary]) throws {
            let store = try BOMStore(bytes: bytes)
            guard let renditions = store.variable(named: AssetCatalogAgreement.renditionsVariable) else {
                throw AssetCatalogCanonicaliserError.missingVariable(AssetCatalogAgreement.renditionsVariable)
            }
            let entries = try BOMTree.leafEntries(store: store, variable: renditions)
            self.store           = store
            self.mode            = mode
            self.report          = report
            renditionBlocks      = entries.map(\.valueOrChild)
            renditionKeys        = try entries.map { try store.block($0.key, referredToBy: "a key of RENDITIONS") }
            renditionDigests     = try entries.map {
                AssetCatalogCanonicaliser.digest(of: try store.block($0.valueOrChild, referredToBy: "a value of RENDITIONS"))
            }
            frame = try store.logicalView().map { variable in
                guard variable.name == AssetCatalogAgreement.renditionsVariable else {
                    return variable
                }
                return BOMStore.LogicalVariable(name: variable.name, data: variable.data, nodes: variable.nodes,
                                                entries: variable.entries.map { BOMStore.LogicalEntry(key: $0.key, value: []) })
            }
        }

        func renditionValue(at position: Int) throws -> [UInt8] {
            try store.block(renditionBlocks[position], referredToBy: "a value of RENDITIONS")
        }

        /// The entry `assetutil` reports for the rendition at `position`, found by the
        /// rendition's digest: the report is not in the order of `RENDITIONS`.
        func reportEntry(forRenditionAt position: Int) -> NSDictionary? {
            let digest = renditionDigests[position]
            return report.dropFirst().first { $0[AssetCatalogGuard.digestKey] as? String == digest }
        }
    }
}

// MARK: - Agreement

enum AssetCatalogAgreement {
    static let renditionsVariable = "RENDITIONS"
    static let renditionNameKey   = "RenditionName"

    /// The compile whose plist and logs are published, and the tree: its own, or its own
    /// with `Assets.car` assembled from the renditions its group agreed on.
    struct Agreed {
        let compile: AssetCatalogCompile
        let entries: [TreeManifestEntry]
    }

    /// What the compiles so far agree on, or nil while they agree on nothing yet.
    static func agreed(_ compiles: [AssetCatalogCompile], guardedBy catalogGuard: AssetCatalogGuard) throws -> Agreed? {
        guard let group = largestGroup(of: compiles), group.count >= 2, let base = group.first else {
            return nil
        }
        guard let catalog = base.catalog else {
            return Agreed(compile: base, entries: base.entries)
        }
        let catalogs = group.compactMap(\.catalog)
        var store = catalog.store
        var assembled = false
        for position in catalog.renditionDigests.indices {
            guard let digest = agreedDigest(catalogs.map { $0.renditionDigests[position] }) else {
                return nil
            }
            guard digest != catalog.renditionDigests[position],
                  let source = catalogs.first(where: { $0.renditionDigests[position] == digest }) else {
                continue
            }
            store.blocks[Int(catalog.renditionBlocks[position])] = try source.renditionValue(at: position)
            assembled = true
        }
        guard assembled else {
            return Agreed(compile: base, entries: base.entries)
        }

        let hash = try store.canonicallyNumbered().serialised().intern()
        try catalogGuard.checkAgreed(hash: hash, reports: catalogs.map(\.report))
        let entries = base.entries.map { entry in
            entry.path == AssetCatalogGuard.catalogFile ? TreeManifestEntry(path: entry.path, hash: hash, mode: catalog.mode) : entry
        }
        return Agreed(compile: base, entries: entries)
    }

    /// The compiles that share one frame, where more compiles share it than share any
    /// other; nil when two frames are shared equally often, since neither is yet the one
    /// actool repeats.
    static func largestGroup(of compiles: [AssetCatalogCompile]) -> [AssetCatalogCompile]? {
        let groups  = groups(of: compiles)
        let largest = groups.map(\.count).max() ?? 0
        let leaders = groups.filter { $0.count == largest }
        return leaders.count == 1 ? leaders.first : nil
    }

    private static func groups(of compiles: [AssetCatalogCompile]) -> [[AssetCatalogCompile]] {
        var groups: [[AssetCatalogCompile]] = []
        for compile in compiles {
            guard let index = groups.firstIndex(where: { $0.first?.sharesFrame(with: compile) == true }) else {
                groups.append([compile])
                continue
            }
            groups[index].append(compile)
        }
        return groups
    }

    /// The drawing at least two compiles made, and more than made any other; nil if there
    /// is none.
    static func agreedDigest(_ digests: [String]) -> String? {
        let tallies = digests.map { digest in (digest, digests.filter { $0 == digest }.count) }
        guard let most = tallies.map(\.1).max(), most >= 2 else {
            return nil
        }
        let leaders = Set(tallies.filter { $0.1 == most }.map(\.0))
        return leaders.count == 1 ? leaders.first : nil
    }

    // MARK: Variance

    /// What kept the compiles from agreeing, the first thing first: where no frame is
    /// shared by more compiles than any other, what differs between two frames; otherwise
    /// the first rendition the largest group has no agreed drawing of.
    static func variance(of compiles: [AssetCatalogCompile]) -> AssetCatalogVariance {
        let groups = groups(of: compiles)
        let largest = groups.map(\.count).max() ?? 0
        let leaders = groups.filter { $0.count == largest }
        guard largest >= 2, leaders.count == 1, let group = leaders.first else {
            guard let first = groups.first?.first, let second = groups.dropFirst().first?.first else {
                return .file(path: AssetCatalogGuard.catalogFile)
            }
            return frameDifference(first, second, compiles: compiles)
        }
        let catalogs = group.compactMap(\.catalog)
        guard let catalog = catalogs.first,
              let position = catalog.renditionDigests.indices.first(where: { position in
                  agreedDigest(catalogs.map { $0.renditionDigests[position] }) == nil
              }) else {
            return .variable(name: renditionsVariable)
        }
        return renditionVariance(at: position, in: catalogs)
    }

    private static func frameDifference(_ first: AssetCatalogCompile, _ second: AssetCatalogCompile,
                                        compiles: [AssetCatalogCompile]) -> AssetCatalogVariance {
        if let path = IBToolCompiler.firstDifference(first.otherEntries, second.otherEntries) {
            return .file(path: path)
        }
        guard first.partialInfoPlist == second.partialInfoPlist else {
            return .file(path: AssetCatalogCompiler.partialInfoPlistFile)
        }
        guard let firstCatalog = first.catalog, let secondCatalog = second.catalog else {
            return .file(path: AssetCatalogGuard.catalogFile)
        }
        let counts = Set(compiles.compactMap { $0.catalog?.renditionDigests.count })
        guard counts.count == 1 else {
            return .renditionCounts(counts: counts.sorted())
        }
        let differing = zip(firstCatalog.frame, secondCatalog.frame).first { $0.0 != $0.1 }
        return .variable(name: differing?.0.name ?? "the variable table")
    }

    private static func renditionVariance(at position: Int, in catalogs: [AssetCatalogCompile.Catalog]) -> AssetCatalogVariance {
        guard let catalog = catalogs.first, let entry = catalog.reportEntry(forRenditionAt: position) else {
            let name = catalogs.first.flatMap { try? $0.renditionValue(at: position) }.flatMap(AssetCatalogCanonicaliser.renditionName(in:))
            return .rendition(rendition: AssetCatalogRendition(name: name ?? "rendition \(position)", renditionName: nil,
                                                               assetType: nil, scale: nil, idiom: nil, appearance: nil),
                              fields: [], packedFromVectors: [])
        }
        let entries  = catalogs.compactMap { $0.reportEntry(forRenditionAt: position) }
        let reported = entries.flatMap { $0.allKeys.compactMap { $0 as? String } }
        let fields   = Set(reported.filter { key in
            Set(entries.map { reportText($0[key]) }).count > 1
        }).sorted().map { key in
            AssetCatalogFieldValues(field: key, givenValues: tally(entries.map { reportText($0[key]) }))
        }
        let assetType = entry["AssetType"] as? String
        let rendition = AssetCatalogRendition(name:          entry["Name"] as? String ?? "rendition \(position)",
                                              renditionName: entry[renditionNameKey] as? String,
                                              assetType:     assetType,
                                              scale:         (entry["Scale"] as? NSNumber)?.intValue,
                                              idiom:         entry["Idiom"] as? String,
                                              appearance:    entry["Appearance"] as? String)
        let packed = assetType == packedImageType ? (try? AssetCatalogAtlas.vectorImages(packedInto: position, of: catalog)) ?? [] : []
        return .rendition(rendition: rendition, fields: fields, packedFromVectors: packed)
    }

    static let packedImageType = "PackedImage"

    /// A value of `assetutil`'s report as text on one line: a list, such as a color's
    /// components, prints over several.
    static func reportText(_ value: Any?) -> String? {
        value.map { "\($0)".split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    }

    /// Each distinct value, first given first, with how many compiles gave it.
    static func tally(_ values: [String?]) -> [AssetCatalogFieldValue] {
        var order: [String?] = []
        var counts: [String?: Int] = [:]
        for value in values {
            if counts[value] == nil {
                order.append(value)
            }
            counts[value, default: 0] += 1
        }
        return order.map { AssetCatalogFieldValue(value: $0, compiles: counts[$0] ?? 0) }
    }
}

// MARK: - Packed atlases

/// actool packs small images of one scale into an atlas, a rendition of its own, and gives
/// each image a rendition that is a link into it: an `INLK` block naming the atlas by its
/// key's attributes and the image's place in it. When an atlas is what differed, the images
/// in it that actool drew from a vector are the ones whose drawing varies.
enum AssetCatalogAtlas {
    /// The link's magic as it is stored, little-endian.
    static let linkMagic = Array("KLNI".utf8)
    /// After the magic: four bytes, the frame's four 32-bit numbers, a 16-bit layout, and
    /// the key's length in bytes, 32-bit.
    static let keyLengthOffset = 4 + 4 + 16 + 2
    static let vectorExtensions = ["pdf", "svg"]

    static func vectorImages(packedInto position: Int, of catalog: AssetCatalogCompile.Catalog) throws -> [String] {
        let attributes = try AssetCatalogCanonicaliser.keyAttributes(in: catalog.store)
        let atlasKey   = catalog.renditionKeys[position]
        let atlas      = Set(attributes.indices.compactMap { index -> UInt32? in
            guard 2 * index + 1 < atlasKey.count else {
                return nil
            }
            let value = atlasKey.littleEndianUInt16(at: 2 * index)
            return value == 0 ? nil : UInt32(attributes[index]) << 16 | UInt32(value)
        })
        var names = Set<String>()
        for other in catalog.renditionBlocks.indices where other != position {
            let value = try catalog.renditionValue(at: other)
            guard let linked = linkedKey(in: value), linked == atlas,
                  let name = AssetCatalogCanonicaliser.renditionName(in: value),
                  vectorExtensions.contains((name as NSString).pathExtension.lowercased()) else {
                continue
            }
            names.insert(name)
        }
        return names.sorted()
    }

    /// The attribute-value pairs of the atlas a link rendition names, each as one number;
    /// nil for a rendition that is no link.
    static func linkedKey(in value: [UInt8]) -> Set<UInt32>? {
        guard let start = value.firstRange(of: linkMagic)?.lowerBound,
              start + keyLengthOffset + 4 <= value.count else {
            return nil
        }
        let keyStart  = start + keyLengthOffset + 4
        let keyLength = Int(value.littleEndianUInt32(at: start + keyLengthOffset))
        guard keyStart + keyLength <= value.count else {
            return nil
        }
        var pairs = Set<UInt32>()
        for pair in 0..<(keyLength / 4) {
            let attribute = value.littleEndianUInt16(at: keyStart + 4 * pair)
            let number    = value.littleEndianUInt16(at: keyStart + 4 * pair + 2)
            if attribute != 0, number != 0 {
                pairs.insert(UInt32(attribute) << 16 | UInt32(number))
            }
        }
        return pairs
    }
}
