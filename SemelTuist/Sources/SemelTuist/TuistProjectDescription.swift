//
//  TuistProjectDescription.swift
//  SemelTuist
//
//  What a `Project.swift` describes, as Semel reads it: the typed value
//  `TuistManifestLoader` publishes and `TuistProjectConverter` reads. It is Semel's own
//  model, not ProjectDescription's types, for the reason `SwiftFormulaConverter` decodes
//  SwiftPM's JSON into its own: the two components agree on this shape, and a manifest
//  API that grows a field changes the decoding in one place (`TuistManifestDump`).
//
//  Canonical by construction: every list whose order a manifest does not mean — a
//  target's destinations, a default-settings exclusion list, both `Set`s in
//  ProjectDescription — is sorted, and the JSON it is published as sorts its keys, so one
//  manifest is one value however the process that ran it ordered its dictionaries.

import Foundation
import SemelApple

/// A path as the manifest states it, unresolved: what it says and what it is relative to.
struct TuistPath: Codable, Equatable, Hashable {

    /// ProjectDescription's `PathType`.
    enum Anchor: String, Codable {
        /// The folder of the manifest: what a string literal in `Project.swift` is.
        case manifest
        /// The project's root, `.relativeToRoot`: the folder holding `Tuist.swift` or `Tuist/`.
        case root
        /// The file that called `.relativeToCurrentFile`, which may be a helper.
        case currentFile
    }

    let path: String
    let anchor: Anchor
    /// For `.currentFile`, the file that named the path, by its path in the input file
    /// system; nil otherwise.
    let callerPath: String?

    init(path: String, anchor: Anchor, callerPath: String? = nil) {
        self.path       = path
        self.anchor     = anchor
        self.callerPath = callerPath
    }
}

/// A build setting's value: one string, or a list Xcode joins with spaces.
enum TuistSettingValue: Codable, Equatable {
    case string(String)
    case array([String])

    /// The value as Xcode reads it from a project file: a list's words, a string's whole.
    var text: String {
        switch self {
        case .string(let value): return value
        case .array(let words):  return words.joined(separator: " ")
        }
    }
}

/// Which of Tuist's default settings a project or target starts from.
enum TuistDefaultSettings: Codable, Equatable {
    /// Every default, less the keys named.
    case recommended(excluding: [String])
    /// Only the defaults a project cannot compile without, less the keys named.
    case essential(excluding: [String])
    case none
}

/// One build configuration of a project, or a target's settings for one.
struct TuistConfiguration: Codable, Equatable {
    let name: String
    /// Whether the configuration is a debug variant, which decides the variant's defaults.
    let isDebug: Bool
    let settings: [String: TuistSettingValue]
    let xcconfig: TuistPath?
}

/// A project's or a target's settings.
struct TuistSettings: Codable, Equatable {
    let base: [String: TuistSettingValue]
    let configurations: [TuistConfiguration]
    let defaultSettings: TuistDefaultSettings

    /// What a manifest that states no settings gets: ProjectDescription's `.default`, a
    /// Debug and a Release configuration over the recommended defaults.
    static let projectDefault = TuistSettings(
        base: [:],
        configurations: [TuistConfiguration(name: "Debug", isDebug: true, settings: [:], xcconfig: nil),
                         TuistConfiguration(name: "Release", isDebug: false, settings: [:], xcconfig: nil)],
        defaultSettings: .recommended(excluding: []))
}

/// Where a target's Info.plist comes from.
enum TuistInfoPlist: Codable, Equatable {
    /// A file of the project, used as it is.
    case file(TuistPath)
    /// These entries and no others, generated.
    case dictionary([String: PlistValue])
    /// Tuist's default entries for the product, with these laid over them, generated.
    case extendingDefault([String: PlistValue])
    /// A build setting naming the file.
    case variable(String)
}

/// One entry of a target's `sources`.
struct TuistSourceGlob: Codable, Equatable {
    let glob: TuistPath
    let excluding: [TuistPath]
    let compilerFlags: String?
}

/// One entry of a target's `resources`.
enum TuistResource: Codable, Equatable {
    /// Every file the pattern matches, less those `excluding` matches; a folder Xcode
    /// takes as one item — a catalog, a bundle — whole.
    case glob(pattern: TuistPath, excluding: [TuistPath])
    /// A folder copied whole, under its own name.
    case folderReference(TuistPath)
}

/// One of a target's dependencies.
enum TuistDependency: Codable, Equatable {
    /// Another target of the same project.
    case target(name: String)
    /// A target of another project, by its folder relative to this project's.
    case project(target: String, path: TuistPath)
    /// A framework or library of the SDK, linked by name.
    case sdk(name: String, kind: SDKKind, isOptional: Bool)

    enum SDKKind: String, Codable {
        case framework
        case library
        case swiftLibrary
    }
}

/// ProjectDescription's `Product`, by the raw values its JSON carries.
enum TuistProduct: String, Codable {
    case app
    case staticLibrary = "static_library"
    case dynamicLibrary = "dynamic_library"
    case framework
    case staticFramework
    case unitTests = "unit_tests"
    case uiTests = "ui_tests"
    case bundle
    case commandLineTool
    case appClip
    case appExtension = "app_extension"
    case watch2App
    case watch2AppContainer
    case watch2Extension
    case tvTopShelfExtension
    case messagesExtension
    case stickerPackExtension = "sticker_pack_extension"
    case xpc
    case systemExtension
    case extensionKitExtension = "extension_kit_extension"
    case macro

    /// Linked statically into whatever depends on it: its objects join the dependent's
    /// link, and no framework is embedded.
    var isStatic: Bool { self == .staticLibrary || self == .staticFramework }
}

/// One target of a project.
struct TuistTarget: Codable, Equatable {
    let name: String
    let product: TuistProduct
    /// `productName:` as the manifest states it; nil for the target's own name, sanitised.
    let productName: String?
    let bundleId: String
    /// ProjectDescription's `Destination` raw values, sorted.
    let destinations: [String]
    /// The deployment target per platform, by ProjectDescription's key: `iOS`, `macOS`.
    let deploymentTargets: [String: String]
    let infoPlist: TuistInfoPlist?
    let sources: [TuistSourceGlob]
    let resources: [TuistResource]
    let dependencies: [TuistDependency]
    let settings: TuistSettings?

    /// Tuist's product name: the one stated, or the target's name with `-` and `/` as `_`
    /// (`Target.sanitizedProductNameFrom`).
    var resolvedProductName: String {
        productName ?? name.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: "/", with: "_")
    }
}

/// A whole `Project.swift`.
struct TuistProjectDescription: Codable, Equatable {
    let name: String
    /// The project's settings; nil when the manifest states none, which is
    /// `TuistSettings.projectDefault`.
    let settings: TuistSettings?
    let targets: [TuistTarget]
    let disablesBundleAccessors: Bool
    let disablesSynthesizedResourceAccessors: Bool
    /// What the manifest asks for that this version of Semel does not build, each as a
    /// phrase naming where — `target App: scripts` — sorted. The converter says them, so a
    /// build that leaves something out says what.
    let unsupported: [String]

    var resolvedSettings: TuistSettings { settings ?? .projectDefault }

    /// The value as it is published: JSON with its keys sorted.
    func canonicalJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    static func decode(json: String) throws -> TuistProjectDescription {
        try JSONDecoder().decode(TuistProjectDescription.self, from: Data(json.utf8))
    }
}

/// What a `Workspace.swift` describes, as Semel reads it: its name and the folders of its
/// projects, each a path or a glob relative to the manifest.
struct TuistWorkspaceDescription: Codable, Equatable {
    let name: String
    let projects: [TuistPath]
}

/// What a `Tuist.swift` says that changes what a build makes: the Swift language mode a
/// target that names none is compiled in, and the configuration a formula that names none
/// builds. Every other option it sets — caching, plugins, generation warnings — changes
/// nothing Semel builds and is named in `ignored`, for the converter to say.
struct TuistConfigDescription: Codable, Equatable {
    let defaultSwiftVersion: String
    let defaultConfiguration: String?
    let ignored: [String]

    static let tuistDefault = TuistConfigDescription(defaultSwiftVersion: TuistBuildSettings.defaultSwiftVersion,
                                                     defaultConfiguration: nil, ignored: [])
}

/// What one manifest describes, as `TuistManifestLoader` publishes it: the kind of manifest
/// is the file's name, and each kind has a model of its own.
enum TuistManifest: Codable, Equatable {
    case project(TuistProjectDescription)
    case workspace(TuistWorkspaceDescription)
    case config(TuistConfigDescription)

    /// The kind of manifest a file of this name is, nil for one that is none.
    enum Kind: Equatable {
        case project, workspace, config

        init?(fileName: String) {
            switch fileName {
            case "Project.swift":   self = .project
            case "Workspace.swift": self = .workspace
            case "Tuist.swift":     self = .config
            default:                return nil
            }
        }
    }

    /// The value as it is published: JSON with its keys sorted.
    func canonicalJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    static func decode(json: String) throws -> TuistManifest {
        try JSONDecoder().decode(TuistManifest.self, from: Data(json.utf8))
    }
}
