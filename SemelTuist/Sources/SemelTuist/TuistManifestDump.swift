//
//  TuistManifestDump.swift
//  SemelTuist
//
//  ProjectDescription's JSON, read into `TuistProjectDescription`. A manifest run with
//  `--tuist-dump` prints its `Project` between two markers as the encoding Swift
//  synthesises for ProjectDescription's `Codable` types: an enum case is an object with
//  one key, the case's name, holding its associated values by label, `_0` for an
//  unlabelled one — `{"string":{"_0":"1"}}`, `{"file":{"path":{…}}}`. That encoding is
//  read here and nowhere else.
//
//  What the model has no place for is not dropped silently: every field a target or the
//  project sets to something other than its default, and which this version of Semel does
//  not build, is named in `unsupported`.

import Foundation
import SemelApple

enum TuistManifestDump {

    /// The markers ProjectDescription prints around the JSON (`Dump.swift`), as Tuist's
    /// `ManifestLoader` looks for them.
    static let startMarker = "TUIST_MANIFEST_START"
    static let endMarker   = "TUIST_MANIFEST_END"

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The output had no markers: the manifest made no `Project`, or printed nothing.
        case noManifestPrinted
        /// The JSON between the markers is not a project ProjectDescription would print.
        case unreadable(reason: String)

        var description: String {
            switch self {
            case .noManifestPrinted:
                return "the manifest printed no project between \(TuistManifestDump.startMarker) and \(TuistManifestDump.endMarker)"
            case .unreadable(let reason):
                return "the manifest's project could not be read: \(reason)"
            }
        }
    }

    /// The JSON between the markers in `output`, the last end marker closing it, as
    /// Tuist reads it; what the manifest printed before and after is its own.
    static func json(inOutput output: String) throws -> String {
        guard let start = output.range(of: startMarker),
              let end = output.range(of: endMarker, options: .backwards),
              start.upperBound <= end.lowerBound else {
            throw Failure.noManifestPrinted
        }
        return String(output[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The project `json` describes. `callerRoot` is the folder the manifest ran in, which
    /// a `.relativeToCurrentFile` path names absolutely: it is taken off, so the path is
    /// the caller's in the input file system.
    static func project(fromJSON json: String, callerRoot: String) throws -> TuistProjectDescription {
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let raw = relativizingCallerPaths(in: parsed, root: callerRoot) as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: raw) else {
            throw Failure.unreadable(reason: "the text between the markers is not a JSON object")
        }
        let project: Project
        do {
            project = try JSONDecoder().decode(Project.self, from: data)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreadable(reason: "\(error)")
        }
        return TuistProjectDescription(name:                                 project.name,
                                       settings:                             project.settings?.model,
                                       targets:                              project.targets.map(\.model),
                                       disablesBundleAccessors:              project.options?.disableBundleAccessors ?? false,
                                       disablesSynthesizedResourceAccessors: project.options?.disableSynthesizedResourceAccessors ?? false,
                                       unsupported:                          unsupported(in: raw, targets: project.targets))
    }

    /// The manifest `json` describes, read as the model of `kind`.
    static func manifest(fromJSON json: String, kind: TuistManifest.Kind, callerRoot: String) throws -> TuistManifest {
        switch kind {
        case .project:   return .project(try project(fromJSON: json, callerRoot: callerRoot))
        case .workspace: return .workspace(try workspace(fromJSON: json, callerRoot: callerRoot))
        case .config:    return .config(try config(fromJSON: json))
        }
    }

    /// The JSON object `json` holds, its caller paths relative to `callerRoot`.
    static func object(fromJSON json: String, callerRoot: String) throws -> [String: Any] {
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let raw = relativizingCallerPaths(in: parsed, root: callerRoot) as? [String: Any] else {
            throw Failure.unreadable(reason: "the text between the markers is not a JSON object")
        }
        return raw
    }

    /// The workspace `json` describes: its name and its projects' folders.
    static func workspace(fromJSON json: String, callerRoot: String) throws -> TuistWorkspaceDescription {
        let raw = try object(fromJSON: json, callerRoot: callerRoot)
        do {
            let workspace = try JSONDecoder().decode(Workspace.self, from: try JSONSerialization.data(withJSONObject: raw))
            return TuistWorkspaceDescription(name: workspace.name, projects: workspace.projects.map(\.model))
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreadable(reason: "\(error)")
        }
    }

    /// The options of a `Tuist.swift` that change what a build makes, and the path of every
    /// other value it sets apart from what `Tuist()` sets, which change nothing Semel builds.
    static func config(fromJSON json: String) throws -> TuistConfigDescription {
        let raw = try object(fromJSON: json, callerRoot: "/")
        guard let defaults = try? JSONSerialization.jsonObject(with: Data(defaultConfigJSON.utf8)) else {
            throw Failure.unreadable(reason: "the default Tuist.swift could not be read")
        }
        let options = ((raw["project"] as? [String: Any])?["tuist"] as? [String: Any])?["generationOptions"] as? [String: Any] ?? [:]
        let applied: Set<String> = ["project.tuist.generationOptions.defaultSwiftVersion",
                                    "project.tuist.generationOptions.defaultConfiguration"]
        let ignored = differingPaths(raw, defaults, at: "").filter { !applied.contains($0) }
        return TuistConfigDescription(defaultSwiftVersion: options["defaultSwiftVersion"] as? String ?? TuistBuildSettings.defaultSwiftVersion,
                                      defaultConfiguration: options["defaultConfiguration"] as? String,
                                      ignored: ignored)
    }

    /// The dotted paths at which `value` differs from `reference`, sorted: into objects key
    /// by key, a list or any other value whole.
    static func differingPaths(_ value: Any?, _ reference: Any?, at path: String) -> [String] {
        guard let object = value as? [String: Any], let referenceObject = reference as? [String: Any] else {
            let same = (value as? NSObject).map { $0.isEqual(reference) } ?? (reference == nil)
            return same ? [] : [path]
        }
        let names = Array(Set(object.keys).union(referenceObject.keys)).sorted()
        return names.flatMap { key in
            differingPaths(object[key], referenceObject[key], at: path.isEmpty ? key : "\(path).\(key)")
        }
    }

    /// What `let tuist = Tuist()` prints with ProjectDescription 4.219.0: every value a
    /// `Tuist.swift` sets apart from these is one it chose.
    static let defaultConfigJSON = """
        {"project":{"tuist":{"compatibleXcodeVersions":{"all":{}},"generationOptions":{"manifestEnvironment":[],\
        "testInsightsDisabled":false,"onOutdatedDependencies":"warn","optionalAuthentication":false,"includeGenerateScheme":true,\
        "warningsAsErrors":{"none":{}},"disablePackageVersionLocking":false,"additionalPackageResolutionArguments":[],\
        "coverage":{"prefixMapping":false,"enabled":false},"enableCaching":false,"enforceExplicitDependencies":false,\
        "buildInsightsDisabled":false,"staticSideEffectsWarningTargets":{"all":{}},"projectFormat":"pbxproj",\
        "defaultSwiftVersion":"5","registryEnabled":false,"disableSandbox":true,"resolveDependenciesWithSystemScm":false},\
        "cacheOptions":{"profiles":{"profileByName":{},"defaultProfile":{"onlyExternal":{}}},"storages":[{"local":{}},\
        {"remote":{}}],"keepSourceTargets":false},"installOptions":{"packageManifestEnvironment":{"usesAutomaticProviderDefaults":true,\
        "excludedVariablePatterns":[],"includedVariablePatterns":[]},"passthroughSwiftPackageManagerArguments":[]},"plugins":[]}},\
        "network":{"proxy":true},"url":"https://tuist.dev","inspectOptions":{"redundantDependencies":{"ignoreTagsMatching":[]}},\
        "xcodeCache":{"upload":true},"testInsights":{"coverage":{"upload":false}}}
        """

    struct Workspace: Decodable {
        let name: String
        let projects: [Path]
    }

    /// `value` with every `callerPath` relative to `root`: ProjectDescription records the
    /// absolute path of the file that made a `.relativeToCurrentFile` path, and the
    /// sandbox's name is in no published value.
    static func relativizingCallerPaths(in value: Any, root: String) -> Any {
        switch value {
        case let object as [String: Any]:
            var result: [String: Any] = [:]
            for (key, child) in object.sorted(by: { $0.key < $1.key }) {
                if key == "callerPath", let absolute = child as? String {
                    result[key] = relative(absolute, under: root)
                    continue
                }
                result[key] = relativizingCallerPaths(in: child, root: root)
            }
            return result
        case let list as [Any]:
            return list.map { relativizingCallerPaths(in: $0, root: root) }
        default:
            return value
        }
    }

    // MARK: - What is not built

    /// A target's keys the model reads, and those that change nothing Semel builds.
    static let readTargetKeys: Set<String> = ["name", "product", "productName", "bundleId", "destinations", "deploymentTargets",
                                              "infoPlist", "sources", "resources", "dependencies", "settings"]
    static let ignoredTargetKeys: Set<String> = ["additionalFiles", "additionalHashingInputs", "environmentVariables",
                                                 "launchArguments", "metadata", "filesGroup", "mergeable", "mergedBinaryType"]
    /// The project's keys likewise. Schemes say how Xcode runs a build, never what it
    /// builds; the resource synthesizers are the converter's to report.
    static let readProjectKeys: Set<String> = ["name", "settings", "targets", "options"]
    static let ignoredProjectKeys: Set<String> = ["additionalFiles", "organizationName", "schemes", "fileHeaderTemplate",
                                                  "resourceSynthesizers", "classPrefix", "developmentRegion"]

    static func unsupported(in raw: [String: Any], targets: [Target]) -> [String] {
        var found: [String] = []
        for key in raw.keys.sorted() where !readProjectKeys.contains(key) && !ignoredProjectKeys.contains(key) {
            if !isEmpty(raw[key]) {
                found.append("project: \(key)")
            }
        }
        let rawTargets = raw["targets"] as? [[String: Any]] ?? []
        for (index, rawTarget) in rawTargets.enumerated() {
            let name = rawTarget["name"] as? String ?? "#\(index)"
            for key in rawTarget.keys.sorted() where !readTargetKeys.contains(key) && !ignoredTargetKeys.contains(key) {
                if !isEmpty(rawTarget[key]) {
                    found.append("target \(name): \(key)")
                }
            }
            if rawTarget["mergeable"] as? Bool == true {
                found.append("target \(name): mergeable")
            }
            if let merged = rawTarget["mergedBinaryType"] as? [String: Any], merged["disabled"] == nil {
                found.append("target \(name): mergedBinaryType")
            }
        }
        for target in targets {
            found += target.unsupported.map { "target \(target.name): \($0)" }
        }
        return found.sorted()
    }

    /// Whether a JSON value says nothing: absent, null, false, an empty list or object.
    static func isEmpty(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull:                  return true
        case let flag as Bool:                return !flag
        case let list as [Any]:               return list.isEmpty
        case let object as [String: Any]:     return object.isEmpty
        case let text as String:              return text.isEmpty
        default:                              return false
        }
    }

    // MARK: - ProjectDescription's encoding

    /// The one key of an enum case's object, and the container holding its values.
    struct CaseKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        static let unlabelled = CaseKey(stringValue: "_0")
    }

    static func enumCase(in decoder: Decoder) throws -> (name: String, values: KeyedDecodingContainer<CaseKey>) {
        let container = try decoder.container(keyedBy: CaseKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw Failure.unreadable(reason: "an enum case at \(decoder.codingPath.map(\.stringValue).joined(separator: ".")) "
                                     + "has \(container.allKeys.count) keys")
        }
        return (key.stringValue, try container.nestedContainer(keyedBy: CaseKey.self, forKey: key))
    }

    struct Path: Decodable {
        let model: TuistPath

        enum CodingKeys: String, CodingKey {
            case pathString, type, callerPath
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let path = try container.decode(String.self, forKey: .pathString)
            let anchor: TuistPath.Anchor
            switch try container.decode(String.self, forKey: .type) {
            case "relativeToManifest":    anchor = .manifest
            case "relativeToRoot":        anchor = .root
            case "relativeToCurrentFile": anchor = .currentFile
            case let other:
                throw Failure.unreadable(reason: "a path of type \(other)")
            }
            let caller = try container.decodeIfPresent(String.self, forKey: .callerPath)
            model = TuistPath(path: path, anchor: anchor, callerPath: anchor == .currentFile ? caller : nil)
        }
    }

    /// `absolute` without the sandbox's name, by either of the names macOS gives a
    /// temporary folder; as it is when it is not below `root`.
    static func relative(_ absolute: String, under root: String) -> String {
        let roots = [root, root.hasPrefix("/private/") ? String(root.dropFirst("/private".count)) : "/private" + root]
        for candidate in roots where absolute.hasPrefix(candidate + "/") {
            return String(absolute.dropFirst(candidate.count + 1))
        }
        return absolute
    }

    struct SettingValue: Decodable {
        let model: TuistSettingValue

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            switch name {
            case "string": model = .string(try values.decode(String.self, forKey: .unlabelled))
            case "array":  model = .array(try values.decode([String].self, forKey: .unlabelled))
            default:       throw Failure.unreadable(reason: "a setting value \(name)")
            }
        }
    }

    struct DefaultSettings: Decodable {
        let model: TuistDefaultSettings

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            let excluding = try values.decodeIfPresent([String].self, forKey: CaseKey(stringValue: "excluding"))?.sorted() ?? []
            switch name {
            case "recommended": model = .recommended(excluding: excluding)
            case "essential":   model = .essential(excluding: excluding)
            case "none":        model = .none
            default:            throw Failure.unreadable(reason: "default settings \(name)")
            }
        }
    }

    struct ConfigurationName: Decodable {
        let rawValue: String
    }

    struct Configuration: Decodable {
        let name: ConfigurationName
        let variant: String
        let settings: [String: SettingValue]
        let xcconfig: Path?

        var model: TuistConfiguration {
            TuistConfiguration(name: name.rawValue, isDebug: variant == "debug",
                               settings: settings.mapValues(\.model), xcconfig: xcconfig?.model)
        }
    }

    struct Settings: Decodable {
        let base: [String: SettingValue]
        let configurations: [Configuration]
        let defaultSettings: DefaultSettings

        var model: TuistSettings {
            TuistSettings(base: base.mapValues(\.model), configurations: configurations.map(\.model),
                          defaultSettings: defaultSettings.model)
        }
    }

    struct DumpedPlistValue: Decodable {
        let model: PlistValue

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            switch name {
            case "string":     model = .string(try values.decode(String.self, forKey: .unlabelled))
            case "integer":    model = .integer(try values.decode(Int.self, forKey: .unlabelled))
            case "real":       model = .real(try values.decode(Double.self, forKey: .unlabelled))
            case "boolean":    model = .boolean(try values.decode(Bool.self, forKey: .unlabelled))
            case "array":      model = .array(try values.decode([DumpedPlistValue].self, forKey: .unlabelled).map(\.model))
            case "dictionary": model = .dictionary(try values.decode([String: DumpedPlistValue].self, forKey: .unlabelled).mapValues(\.model))
            default:           throw Failure.unreadable(reason: "a plist value \(name)")
            }
        }
    }

    struct InfoPlist: Decodable {
        let model: TuistInfoPlist

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            switch name {
            case "file":
                model = .file(try values.decode(Path.self, forKey: CaseKey(stringValue: "path")).model)
            case "dictionary":
                model = .dictionary(try values.decode([String: DumpedPlistValue].self, forKey: .unlabelled).mapValues(\.model))
            case "extendingDefault":
                model = .extendingDefault(try values.decode([String: DumpedPlistValue].self, forKey: CaseKey(stringValue: "with")).mapValues(\.model))
            case "variable":
                model = .variable(try values.decode(String.self, forKey: .unlabelled))
            default:
                throw Failure.unreadable(reason: "an Info.plist \(name)")
            }
        }
    }

    struct SourceGlob: Decodable {
        let glob: Path
        let excluding: [Path]
        let compilerFlags: String?
        let type: String?
        let codeGen: String?
    }

    struct SourceFilesList: Decodable {
        let globs: [SourceGlob]
    }

    struct Resource: Decodable {
        let model: TuistResource
        /// What the entry sets that `model` has no place for.
        let unsupported: [String]

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            let tags = try values.decodeIfPresent([String].self, forKey: CaseKey(stringValue: "tags")) ?? []
            let condition = values.contains(CaseKey(stringValue: "inclusionCondition"))
            var unsupported: [String] = []
            if !tags.isEmpty {
                unsupported.append("resource tags (on-demand resources)")
            }
            if condition {
                unsupported.append("resource inclusion conditions")
            }
            switch name {
            case "glob":
                model = .glob(pattern: try values.decode(Path.self, forKey: CaseKey(stringValue: "pattern")).model,
                              excluding: try values.decodeIfPresent([Path].self, forKey: CaseKey(stringValue: "excluding"))?.map(\.model) ?? [])
            case "folderReference":
                model = .folderReference(try values.decode(Path.self, forKey: CaseKey(stringValue: "path")).model)
            default:
                throw Failure.unreadable(reason: "a resource \(name)")
            }
            self.unsupported = unsupported
        }
    }

    struct ResourceFileElements: Decodable {
        let resources: [Resource]
    }

    struct Dependency: Decodable {
        /// Nil for a dependency this version of Semel does not build, which `described` names.
        let model: TuistDependency?
        let described: String

        init(from decoder: Decoder) throws {
            let (name, values) = try TuistManifestDump.enumCase(in: decoder)
            let condition = values.contains(CaseKey(stringValue: "condition"))
            switch name {
            case "target" where !condition:
                let target = try values.decode(String.self, forKey: CaseKey(stringValue: "name"))
                let status = try values.decodeIfPresent(String.self, forKey: CaseKey(stringValue: "status")) ?? "required"
                model = status == "required" ? .target(name: target) : nil
                described = "target(\(target), \(status))"
            case "project" where !condition:
                let target = try values.decode(String.self, forKey: CaseKey(stringValue: "target"))
                let path = try values.decode(Path.self, forKey: CaseKey(stringValue: "path")).model
                let status = try values.decodeIfPresent(String.self, forKey: CaseKey(stringValue: "status")) ?? "required"
                model = status == "required" ? .project(target: target, path: path) : nil
                described = "project(\(target), \(status))"
            case "sdk" where !condition:
                let sdk = try values.decode(String.self, forKey: CaseKey(stringValue: "name"))
                let kind = try values.decode(String.self, forKey: CaseKey(stringValue: "type"))
                let status = try values.decodeIfPresent(String.self, forKey: CaseKey(stringValue: "status")) ?? "required"
                model = TuistDependency.SDKKind(rawValue: kind).map { .sdk(name: sdk, kind: $0, isOptional: status == "optional") }
                described = "sdk(\(sdk))"
            default:
                let label = ["name", "target", "product"].lazy
                    .compactMap { try? values.decode(String.self, forKey: CaseKey(stringValue: $0)) }
                    .first
                model = nil
                described = label.map { "\(name)(\($0))" } ?? name
            }
        }
    }

    struct DeploymentTargets: Decodable {
        let iOS: String?
        let macOS: String?
        let watchOS: String?
        let tvOS: String?
        let visionOS: String?

        var byPlatform: [String: String] {
            var result: [String: String] = [:]
            result["iOS"]      = iOS
            result["macOS"]    = macOS
            result["watchOS"]  = watchOS
            result["tvOS"]     = tvOS
            result["visionOS"] = visionOS
            return result
        }
    }

    struct Target: Decodable {
        let name: String
        let product: TuistProduct
        let productName: String?
        let bundleId: String
        let destinations: [String]
        let deploymentTargets: DeploymentTargets?
        let infoPlist: InfoPlist?
        let sources: SourceFilesList?
        let resources: ResourceFileElements?
        let dependencies: [Dependency]
        let settings: Settings?

        var model: TuistTarget {
            TuistTarget(name:              name,
                        product:           product,
                        productName:       productName,
                        bundleId:          bundleId,
                        destinations:      destinations.sorted(),
                        deploymentTargets: deploymentTargets?.byPlatform ?? [:],
                        infoPlist:         infoPlist?.model,
                        sources:           (sources?.globs ?? []).map {
                                               TuistSourceGlob(glob: $0.glob.model, excluding: $0.excluding.map(\.model),
                                                               compilerFlags: $0.compilerFlags)
                                           },
                        resources:         (resources?.resources ?? []).map(\.model),
                        dependencies:      dependencies.compactMap(\.model),
                        settings:          settings?.model)
        }

        /// What this target sets inside the fields the model reads that the model does not
        /// carry, or that Semel does not build yet.
        var unsupported: [String] {
            var found: [String] = []
            for dependency in dependencies where dependency.model == nil {
                found.append("dependency \(dependency.described)")
            }
            for glob in sources?.globs ?? [] {
                if glob.compilerFlags != nil {
                    found.append("compiler flags on \(glob.glob.model.path)")
                }
                if let type = glob.type, type != "alwaysPresent" {
                    found.append("\(type) sources \(glob.glob.model.path)")
                }
                if glob.codeGen != nil {
                    found.append("code generation for \(glob.glob.model.path)")
                }
            }
            found += (resources?.resources ?? []).flatMap(\.unsupported)
            if case .variable = infoPlist?.model {
                found.append("an Info.plist named by a build setting")
            }
            return found
        }
    }

    struct Options: Decodable {
        let disableBundleAccessors: Bool?
        let disableSynthesizedResourceAccessors: Bool?
    }

    struct Project: Decodable {
        let name: String
        let settings: Settings?
        let targets: [Target]
        let options: Options?
    }
}
