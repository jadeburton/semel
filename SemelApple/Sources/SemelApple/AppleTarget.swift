//
//  AppleTarget.swift
//  SemelApple
//
//  An Apple target as Semel builds it, whatever project format described it: what an
//  application, an extension, a test bundle, a command-line tool, a framework or a static
//  library is made of, resolved — every source by its path in the input file system, every
//  resource placed in the bundle, every dependency named — and its evaluated build
//  settings beside it. `AppleTargetEmitter` turns one into the formula that builds it.
//
//  A front end fills one from its own format: `XcodeFormulaEmitter` from an `.xcodeproj`
//  and the folders its targets walk; SemelTuist's converter from a `Project.swift`. Each
//  front end decides what its format means — which files a synchronized folder or a glob
//  holds, which of them Xcode would compile or copy — and the layer decides how Semel's
//  nodes build that, once, for both (docs/superpowers/specs/2026-12-11-semel-tuist-manifests-design.md,
//  decision 1).

import Foundation
import SemelNodeKit

public struct AppleTarget {

    /// What the target makes.
    public enum Product: Equatable, Sendable {
        case application
        case appExtension
        case commandLineTool
        case unitTestBundle
        case uiTestBundle
        /// A dynamic framework, built, laid out versioned and embedded where its consumer
        /// copies it.
        case framework
        /// A static framework or a static library: its archive is no product of its own
        /// (decision 5). Its module is compiled for what imports it and its objects are
        /// linked into the application or test bundle that links it.
        case staticFramework
        case staticLibrary

        public var isStatic: Bool { self == .staticFramework || self == .staticLibrary }
        public var isTestBundle: Bool { self == .unitTestBundle || self == .uiTestBundle }

        /// The package type Xcode gives the product (`PRODUCT_BUNDLE_PACKAGE_TYPE`), nil for
        /// one with no bundle.
        public var packageType: String? {
            switch self {
            case .application:                             return "APPL"
            case .appExtension:                            return "XPC!"
            case .framework, .staticFramework:             return "FMWK"
            case .unitTestBundle, .uiTestBundle:           return "BNDL"
            case .commandLineTool, .staticLibrary:         return nil
            }
        }
    }

    /// A file by the key a node takes it under and its path in the input file system.
    public struct File: Equatable, Sendable {
        public let key: String
        public let path: String

        public init(key: String, path: String) {
            self.key  = key
            self.path = path
        }
    }

    /// A target of the same build whose module this one compiles against and whose objects
    /// it links: a static framework or library (decision 5), by the stem of its funcs.
    public struct StaticDependency: Equatable, Sendable {
        /// `GreetingKit` for `compiler_GreetingKit()`.
        public let functionStem: String
        public let moduleName: String

        public init(functionStem: String, moduleName: String) {
            self.functionStem = functionStem
            self.moduleName   = moduleName
        }
    }

    /// What the target's bundle holds besides code, each placed: by its path in the
    /// bundle's resources (`File.key`) and its path in the input file system.
    public struct Resources: Equatable, Sendable {
        /// Asset catalogs and icons, compiled together by actool; by path.
        public var catalogs: [String] = []
        /// String catalogs, each compiled by itself.
        public var stringCatalogs: [File] = []
        /// Interface Builder documents, each at the place its compiled form takes.
        public var interfaceDocuments: [File] = []
        /// Files copied as they are.
        public var copiedFiles: [File] = []
        /// Folders copied whole, links kept, each under its own place.
        public var copiedFolders: [File] = []
        /// Core Data models, each with the version a versioned model names current.
        public var dataModels: [DataModel] = []

        public init() {}
    }

    public struct DataModel: Equatable, Sendable {
        public let path: String
        public let currentVersion: String?

        public init(path: String, currentVersion: String?) {
            self.path           = path
            self.currentVersion = currentVersion
        }
    }

    /// The frameworks a target compiles and links against that are not the SDK's or a
    /// package's: prebuilt ones in the project's tree, by their paths relative to its
    /// folder, and ones another target of the build makes, by file name.
    struct Frameworks: Equatable {
        /// Linked by the frameworks phase.
        var linked: [String] = []
        /// Found by a framework search path and compiled against only.
        var searched: [String] = []
        /// Of `linked`, the ones a copy-files phase embeds.
        var embedded: [String] = []
        /// Built by another target and linked, in the order the target names them.
        var built: [String] = []
        /// Built by another target the target depends on without linking it: compiled
        /// against only, as Xcode finds it in the products folder.
        var builtCompiledAgainst: [String] = []
        /// Of `built`, the ones a copy-files phase embeds.
        var builtEmbedded: [String] = []
    }

    /// Something a copy-files phase puts into the bundle, resolved to its folder there.
    enum PhaseCopy: Equatable {
        /// A file, under its own name, at `destination` (`""` for the bundle's root).
        case file(destination: String, name: String, source: String)
        /// A folder, whole, under its own name.
        case folder(destination: String, name: String, source: String)
        /// A copy to a destination outside the bundle, which the formula says it leaves.
        case outside(note: String)
    }

    /// A run-script phase (B-172): its script, the shell it names, the paths it declares,
    /// and whether it runs once the bundle is assembled — after the sources and resources
    /// phases, as an app's copy of its Firebase configuration does — or before them, where
    /// a script generates sources, which no phase here runs.
    public struct ScriptPhase: Equatable, Sendable {
        public let name: String
        public let script: String
        public let shellPath: String
        public let inputPaths: [String]
        public let outputPaths: [String]
        public let runsOnTheBundle: Bool

        public init(name: String, script: String, shellPath: String, inputPaths: [String], outputPaths: [String],
                    runsOnTheBundle: Bool) {
            self.name            = name
            self.script          = script
            self.shellPath       = shellPath
            self.inputPaths      = inputPaths
            self.outputPaths     = outputPaths
            self.runsOnTheBundle = runsOnTheBundle
        }
    }

    // MARK: - What the target is

    public let name: String
    public let product: Product
    /// `Ice Cubes.app`, `Share.appex`, `SPMySQL.framework`.
    public let productFileName: String
    /// The folder the target's project is in, which its relative settings —
    /// `CODE_SIGN_ENTITLEMENTS`, `MODULEMAP_FILE`, a script's `SRCROOT` — start from.
    public let projectFolder: String
    /// The stem of the target's funcs: `compiler_<stem>()`. The target's name made an
    /// identifier unless a front end has to tell two targets of one name apart.
    public var functionStem: String
    /// The target's settings, evaluated as Xcode evaluates them for this build.
    public var settings: XcodeBuildSettings

    // MARK: Swift

    /// Folders compiled whole, by path: an Xcode synchronized folder.
    public var sourceFolders: [String] = []
    /// What the folders' exceptions leave out, each relative to its folder.
    public var excludedPaths: [String] = []
    /// Swift sources one by one, each under the key the compiler places it at.
    public var swiftSources: [File] = []
    /// The package products the target compiles and links against, by product name.
    public var packageProducts: [String] = []
    /// The static targets of the build it compiles against and links in, its whole static
    /// closure, flattened, as Xcode links a static target's dependencies into the first
    /// non-static target above them.
    public var staticDependencies: [StaticDependency] = []

    // MARK: C-family

    var objectiveC = AppleTargetEmitter.ObjectiveCSources()

    // MARK: Linking

    /// The SDK's frameworks, linked by name.
    public var sdkFrameworks: [String] = []
    /// The SDK's frameworks linked weakly, as a dependency marked optional is.
    public var weakSDKFrameworks: [String] = []
    /// The SDK's libraries, by the name `-l` takes: `z` for `libz.tbd`.
    public var sdkLibraries: [String] = []
    /// Libraries of the project's tree linked by their file, relative to its folder.
    var libraryFiles: [String] = []
    var frameworks = Frameworks()

    // MARK: Bundle

    public var resources = Resources()
    /// The project's own Info.plist file, by path, the base the keys are laid over.
    public var infoPlistFile: String?
    /// Entries the front end writes into the plist itself — the content Tuist generates for
    /// `.extendingDefault` — beneath the keys Xcode's processing adds.
    public var infoPlistEntries: [String: PlistValue] = [:]
    var phaseCopies: [PhaseCopy] = []
    public var scriptPhases: [ScriptPhase] = []
    /// What the front end leaves out of this target's build, said in the formula.
    var notes: [String] = []

    // MARK: A framework's own parts

    /// A framework's headers phase: public ones to `Headers/`, private to
    /// `PrivateHeaders/`, relative to the project's folder.
    var publicHeaders: [String] = []
    var privateHeaders: [String] = []
    /// Files of the project's tree a phase copies beside the executable, relative to its folder.
    var executableCopies: [String] = []

    public init(name: String, product: Product, productFileName: String, projectFolder: String, settings: XcodeBuildSettings) {
        self.name            = name
        self.product         = product
        self.productFileName = productFileName
        self.projectFolder   = projectFolder
        self.settings        = settings
        functionStem         = FormulaIdentifier.sanitized(name)
    }

    var isExtension: Bool { product == .appExtension }
    var isUITestBundle: Bool { product == .uiTestBundle }
}

/// What a unit-test bundle takes from the application that hosts it: the module its
/// `@testable import` reads, the package products that module was compiled against, and
/// the executable it is linked against and loaded into (B-172).
struct TestHost: Equatable {
    /// `compiler_App`.
    let compilerFunction: String
    let moduleName: String
    /// `executable_App().output`.
    let executable: String
    let packageProducts: [String]
}

/// A property-list value, typed: what a front end hands the plist as entries, and what a
/// Tuist manifest's `InfoPlist` holds.
public indirect enum PlistValue: Codable, Equatable, Sendable {
    case string(String)
    case integer(Int)
    case real(Double)
    case boolean(Bool)
    case dictionary([String: PlistValue])
    case array([PlistValue])

    /// The value as `JSONSerialization` and `PropertyListSerialization` take one.
    public var propertyListObject: Any {
        switch self {
        case .string(let value):     return value
        case .integer(let value):    return value
        case .real(let value):       return value
        case .boolean(let value):    return value
        case .array(let values):     return values.map(\.propertyListObject)
        case .dictionary(let pairs): return pairs.mapValues(\.propertyListObject)
        }
    }
}
