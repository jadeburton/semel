//
//  TuistBuildSettings.swift
//  SemelTuist
//
//  The build settings `tuist generate` writes into a project file, and what Xcode makes of
//  them: the first of Tuist's generator steps Semel reproduces (the design's "mapper 1").
//
//  Tuist writes, per configuration, a project level and a target level. The project level
//  is its default project settings (`DefaultSettingsProvider.projectSettings`, which takes
//  XcodeProj's `BuildSettingsProvider.projectDefault`), then the manifest's project `base`,
//  then that configuration's settings. The target level is its default target settings
//  (`BuildSettingsProvider.targetDefault` for the platform, the product and Swift, then
//  `SWIFT_VERSION` 5 unless the project sets one), then what it derives from the target —
//  the bundle identifier, the Info.plist it generated, `SDKROOT`, the product name, the
//  device families and the deployment targets (`ConfigGenerator`) — then the target's
//  `base` and that configuration's settings. Each layer is laid over the last as Tuist's
//  `SettingsHelper.extend` lays it: a value replaces the one below it unless it names
//  `$(inherited)`, when the two are joined.
//
//  The tables are Tuist 4.219.0's and XcodeProj 9.17.8's, for the platforms and products
//  M1 builds: iOS and macOS, applications, static frameworks and static libraries. A
//  product outside them gets its platform's settings only.

import Foundation

enum TuistBuildSettings {

    // MARK: - Tuist's defaults

    /// `BuildSettingsProvider.projectDefault(variant: .all)`.
    static let projectAll: [String: TuistSettingValue] = [
        "ALWAYS_SEARCH_USER_PATHS": .string("NO"),
        "CLANG_ANALYZER_LOCALIZABILITY_NONLOCALIZED": .string("YES"),
        "CLANG_ANALYZER_NONNULL": .string("YES"),
        "CLANG_ANALYZER_NUMBER_OBJECT_CONVERSION": .string("YES_AGGRESSIVE"),
        "CLANG_CXX_LANGUAGE_STANDARD": .string("gnu++14"),
        "CLANG_CXX_LIBRARY": .string("libc++"),
        "CLANG_ENABLE_MODULES": .string("YES"),
        "CLANG_ENABLE_OBJC_ARC": .string("YES"),
        "CLANG_ENABLE_OBJC_WEAK": .string("YES"),
        "CLANG_WARN__DUPLICATE_METHOD_MATCH": .string("YES"),
        "CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING": .string("YES"),
        "CLANG_WARN_BOOL_CONVERSION": .string("YES"),
        "CLANG_WARN_COMMA": .string("YES"),
        "CLANG_WARN_CONSTANT_CONVERSION": .string("YES"),
        "CLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS": .string("YES"),
        "CLANG_WARN_DIRECT_OBJC_ISA_USAGE": .string("YES_ERROR"),
        "CLANG_WARN_DOCUMENTATION_COMMENTS": .string("YES"),
        "CLANG_WARN_EMPTY_BODY": .string("YES"),
        "CLANG_WARN_ENUM_CONVERSION": .string("YES"),
        "CLANG_WARN_INFINITE_RECURSION": .string("YES"),
        "CLANG_WARN_INT_CONVERSION": .string("YES"),
        "CLANG_WARN_NON_LITERAL_NULL_CONVERSION": .string("YES"),
        "CLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF": .string("YES"),
        "CLANG_WARN_OBJC_LITERAL_CONVERSION": .string("YES"),
        "CLANG_WARN_OBJC_ROOT_CLASS": .string("YES_ERROR"),
        "CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER": .string("YES"),
        "CLANG_WARN_RANGE_LOOP_ANALYSIS": .string("YES"),
        "CLANG_WARN_STRICT_PROTOTYPES": .string("YES"),
        "CLANG_WARN_SUSPICIOUS_MOVE": .string("YES"),
        "CLANG_WARN_UNGUARDED_AVAILABILITY": .string("YES_AGGRESSIVE"),
        "CLANG_WARN_UNREACHABLE_CODE": .string("YES"),
        "COPY_PHASE_STRIP": .string("NO"),
        "DEAD_CODE_STRIPPING": .string("YES"),
        "ENABLE_STRICT_OBJC_MSGSEND": .string("YES"),
        "GCC_C_LANGUAGE_STANDARD": .string("gnu11"),
        "GCC_NO_COMMON_BLOCKS": .string("YES"),
        "GCC_WARN_64_TO_32_BIT_CONVERSION": .string("YES"),
        "GCC_WARN_ABOUT_RETURN_TYPE": .string("YES_ERROR"),
        "GCC_WARN_UNDECLARED_SELECTOR": .string("YES"),
        "GCC_WARN_UNINITIALIZED_AUTOS": .string("YES_AGGRESSIVE"),
        "GCC_WARN_UNUSED_FUNCTION": .string("YES"),
        "GCC_WARN_UNUSED_VARIABLE": .string("YES"),
        "PRODUCT_NAME": .string("$(TARGET_NAME)"),
    ]

    /// `BuildSettingsProvider.projectDefault(variant: .debug)`.
    static let projectDebug: [String: TuistSettingValue] = [
        "DEBUG_INFORMATION_FORMAT": .string("dwarf"),
        "ENABLE_TESTABILITY": .string("YES"),
        "GCC_DYNAMIC_NO_PIC": .string("NO"),
        "GCC_OPTIMIZATION_LEVEL": .string("0"),
        "GCC_PREPROCESSOR_DEFINITIONS": .array(["DEBUG=1", "$(inherited)"]),
        "MTL_ENABLE_DEBUG_INFO": .string("YES"),
        "ONLY_ACTIVE_ARCH": .string("YES"),
    ]

    /// `BuildSettingsProvider.projectDefault(variant: .release)`.
    static let projectRelease: [String: TuistSettingValue] = [
        "DEBUG_INFORMATION_FORMAT": .string("dwarf-with-dsym"),
        "ENABLE_NS_ASSERTIONS": .string("NO"),
        "MTL_ENABLE_DEBUG_INFO": .string("NO"),
        "VALIDATE_PRODUCT": .string("YES"),
    ]

    /// `DefaultSettingsProvider.essentialProjectSettings`: what `.essential` keeps.
    static let essentialProjectKeys: Set<String> = [
        "ALWAYS_SEARCH_USER_PATHS", "DEBUG_INFORMATION_FORMAT", "ENABLE_NS_ASSERTIONS", "ENABLE_TESTABILITY",
        "GCC_DYNAMIC_NO_PIC", "GCC_OPTIMIZATION_LEVEL", "GCC_PREPROCESSOR_DEFINITIONS", "MTL_ENABLE_DEBUG_INFO",
        "ONLY_ACTIVE_ARCH", "CLANG_ANALYZER_NONNULL", "CLANG_ANALYZER_NUMBER_OBJECT_CONVERSION",
        "CLANG_CXX_LANGUAGE_STANDARD", "CLANG_ENABLE_MODULES", "CLANG_ENABLE_OBJC_ARC", "CLANG_ENABLE_OBJC_WEAK",
        "COPY_PHASE_STRIP", "ENABLE_STRICT_OBJC_MSGSEND", "GCC_C_LANGUAGE_STANDARD", "GCC_NO_COMMON_BLOCKS",
        "PRODUCT_NAME", "VALIDATE_PRODUCT",
    ]

    /// `DefaultSettingsProvider.essentialTargetSettings`.
    static let essentialTargetKeys: Set<String> = [
        "SDKROOT", "CODE_SIGN_IDENTITY", "LD_RUNPATH_SEARCH_PATHS", "ONLY_ACTIVE_ARCH", "SWIFT_OPTIMIZATION_LEVEL",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS", "CURRENT_PROJECT_VERSION", "DEFINES_MODULE", "DYLIB_COMPATIBILITY_VERSION",
        "DYLIB_CURRENT_VERSION", "DYLIB_INSTALL_NAME_BASE", "INSTALL_PATH", "PRODUCT_NAME", "SKIP_INSTALL",
        "VERSION_INFO_PREFIX", "VERSIONING_SYSTEM", "TARGETED_DEVICE_FAMILY", "EXECUTABLE_PREFIX", "COMBINE_HIDPI_IMAGES",
        "WRAPPER_EXTENSION", "SWIFT_VERSION", "TEST_TARGET_NAME", "TEST_HOST", "BUNDLE_LOADER",
    ]

    /// Tuist's `defaultSwiftVersionValue`: the `SWIFT_VERSION` a target gets when the
    /// project's base sets none.
    static let defaultSwiftVersion = "5"

    /// The platform a target's destinations are on, as XcodeProj's tables name it; nil
    /// for a target on several, which M1 does not build.
    static func platform(of target: TuistTarget) -> String? {
        let platforms = Array(Set(target.destinations.compactMap(platformName(ofDestination:)))).sorted()
        return platforms.count == 1 ? platforms.first : nil
    }

    /// ProjectDescription's `Destination.platform`.
    static func platformName(ofDestination destination: String) -> String? {
        switch destination {
        case "iPhone", "iPad", "macCatalyst", "macWithiPadDesign", "appleVisionWithiPadDesign": return "iOS"
        case "mac":                                                                             return "macOS"
        case "appleTv":                                                                         return "tvOS"
        case "appleWatch":                                                                      return "watchOS"
        case "appleVision":                                                                     return "visionOS"
        default:                                                                                return nil
        }
    }

    /// `BuildSettingsProvider.targetDefault(variant:platform:product:swift: true)`, for the
    /// products M1 builds, the platform's own and the product's laid over them.
    static func targetDefaults(platform: String?, product: TuistProduct, isDebug: Bool) -> [String: TuistSettingValue] {
        var settings: [String: TuistSettingValue] = [:]
        switch platform {
        case "iOS":
            settings.merge(["SDKROOT": .string("iphoneos"), "CODE_SIGN_IDENTITY": .string("iPhone Developer"),
                            "TARGETED_DEVICE_FAMILY": .string("1,2")]) { _, new in new }
        case "macOS":
            settings.merge(["SDKROOT": .string("macosx"), "CODE_SIGN_IDENTITY": .string("-")]) { _, new in new }
        default:
            break
        }
        let isFramework = product == .framework || product == .staticFramework
        if product == .app {
            settings.merge(["ASSETCATALOG_COMPILER_APPICON_NAME": .string("AppIcon"),
                            "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": .string("AccentColor"),
                            "ENABLE_PREVIEWS": .string("YES")]) { _, new in new }
        }
        if isFramework {
            settings.merge(["CODE_SIGN_IDENTITY": .string(""), "CURRENT_PROJECT_VERSION": .string("1"),
                            "DEFINES_MODULE": .string("YES"), "DYLIB_COMPATIBILITY_VERSION": .string("1"),
                            "DYLIB_CURRENT_VERSION": .string("1"), "DYLIB_INSTALL_NAME_BASE": .string("@rpath"),
                            "INSTALL_PATH": .string("$(LOCAL_LIBRARY_DIR)/Frameworks"),
                            "PRODUCT_NAME": .string("$(TARGET_NAME:c99extidentifier)"), "SKIP_INSTALL": .string("YES"),
                            "VERSION_INFO_PREFIX": .string(""), "VERSIONING_SYSTEM": .string("apple-generic")]) { _, new in new }
        }
        switch (platform, product, isFramework) {
        case ("iOS", .app, _):
            settings["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/Frameworks"])
        case ("macOS", .app, _):
            settings["COMBINE_HIDPI_IMAGES"] = .string("YES")
            settings["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/../Frameworks"])
        case ("iOS", _, true):
            settings["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"])
        case ("macOS", _, true):
            settings["COMBINE_HIDPI_IMAGES"] = .string("YES")
            settings["FRAMEWORK_VERSION"] = .string("A")
            settings["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/../Frameworks", "@loader_path/../Frameworks"])
        case ("iOS", .staticLibrary, _):
            settings["OTHER_LDFLAGS"] = .string("-ObjC")
            settings["SKIP_INSTALL"] = .string("YES")
        case ("macOS", .staticLibrary, _):
            settings["EXECUTABLE_PREFIX"] = .string("lib")
            settings["SKIP_INSTALL"] = .string("YES")
        default:
            break
        }
        if isDebug {
            settings["SWIFT_OPTIMIZATION_LEVEL"] = .string("-Onone")
            settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = .array(["$(inherited)", "DEBUG"])
            settings["SWIFT_COMPILATION_MODE"] = .string("singlefile")
        } else {
            settings["SWIFT_OPTIMIZATION_LEVEL"] = .string("-O")
            settings["SWIFT_COMPILATION_MODE"] = .string("wholemodule")
        }
        if isFramework {
            settings["DEFINES_MODULE"] = .string("YES")
        }
        return settings
    }

    /// The defaults a `DefaultSettings` keeps: all but the excluded under `.recommended`,
    /// the essential keys but the excluded under `.essential`, none under `.none`.
    static func filtered(_ settings: [String: TuistSettingValue], by defaults: TuistDefaultSettings,
                         essential: Set<String>) -> [String: TuistSettingValue] {
        switch defaults {
        case .recommended(let excluding):
            return settings.filter { !excluding.contains($0.key) }
        case .essential(let excluding):
            return settings.filter { essential.contains($0.key) && !excluding.contains($0.key) }
        case .none:
            return [:]
        }
    }

    // MARK: - Layering

    /// `other` laid over `settings` as `SettingsHelper.extend` lays it.
    static func extend(_ settings: inout [String: TuistSettingValue], with other: [String: TuistSettingValue]) {
        for key in other.keys.sorted() {
            guard let new = other[key] else {
                continue
            }
            settings[key] = merged(old: settings[key], new: new)
        }
    }

    static let inherited = "$(inherited)"

    /// `SettingsHelper.merge`: the new value, unless it names `$(inherited)`, when the old
    /// value's words join it, the `$(inherited)` words first.
    static func merged(old: TuistSettingValue?, new: TuistSettingValue) -> TuistSettingValue {
        guard let old, old != new else {
            return new
        }
        let newWords: [String]
        switch new {
        case .string(let value):
            guard value.contains(inherited) else { return new }
            newWords = [value]
        case .array(let values):
            guard values.contains(inherited) else { return new }
            newWords = values
        }
        let oldWords: [String]
        switch old {
        case .string(let value): oldWords = [value]
        case .array(let values): oldWords = values
        }
        let joined = oldWords + newWords
        // `sortAndTrim`: what names `$(inherited)` first, once.
        var result: [String] = []
        for word in joined.filter({ $0.contains(inherited) }) + joined.filter({ !$0.contains(inherited) })
        where !(word == inherited && result.contains(inherited)) {
            result.append(word)
        }
        return .array(result)
    }

    // MARK: - The two levels Tuist writes

    /// The project level for `configuration`.
    static func projectLevel(project: TuistProjectDescription, configuration: TuistConfiguration) -> [String: TuistSettingValue] {
        let projectSettings = project.resolvedSettings
        var defaults = projectAll
        extend(&defaults, with: configuration.isDebug ? projectDebug : projectRelease)
        var settings = filtered(defaults, by: projectSettings.defaultSettings, essential: essentialProjectKeys)
        extend(&settings, with: projectSettings.base)
        extend(&settings, with: configuration.settings)
        return settings
    }

    /// The target level for `configuration`, given the Info.plist path Tuist would point it
    /// at, if any.
    static func targetLevel(target: TuistTarget, project: TuistProjectDescription,
                            configuration: TuistConfiguration, infoPlistPath: String?) -> [String: TuistSettingValue] {
        let platform = platform(of: target)
        let defaultSettings = target.settings?.defaultSettings ?? project.resolvedSettings.defaultSettings
        var defaults = targetDefaults(platform: platform, product: target.product, isDebug: configuration.isDebug)
        if project.resolvedSettings.base["SWIFT_VERSION"] == nil {
            defaults["SWIFT_VERSION"] = .string(defaultSwiftVersion)
        }
        var settings = filtered(defaults, by: defaultSettings, essential: essentialTargetKeys)

        // `ConfigGenerator.updateTargetDerived`: replaces rather than extends.
        settings.merge(derived(target: target, platform: platform, infoPlistPath: infoPlistPath)) { _, derived in derived }

        extend(&settings, with: target.settings?.base ?? [:])
        let targetConfiguration = target.settings?.configurations.first { $0.name == configuration.name }
        extend(&settings, with: targetConfiguration?.settings ?? [:])
        return settings
    }

    /// What `ConfigGenerator` derives from the target itself.
    static func derived(target: TuistTarget, platform: String?, infoPlistPath: String?) -> [String: TuistSettingValue] {
        var settings: [String: TuistSettingValue] = ["PRODUCT_BUNDLE_IDENTIFIER": .string(target.bundleId),
                                                     "PRODUCT_NAME": .string(target.resolvedProductName)]
        if let infoPlistPath {
            settings["INFOPLIST_FILE"] = .string(infoPlistPath)
        }
        switch platform {
        case "iOS":   settings["SDKROOT"] = .string("iphoneos")
        case "macOS": settings["SDKROOT"] = .string("macosx")
        default:      settings["SDKROOT"] = .string("auto")
        }
        if target.product == .staticFramework {
            settings["MACH_O_TYPE"] = .string("staticlib")
        }
        var families: [String] = []
        let destinations = target.destinations
        for entry in Self.deviceFamilies where destinations.contains(entry.destination) {
            families.append(entry.family)
        }
        if !families.isEmpty {
            settings["TARGETED_DEVICE_FAMILY"] = .string(families.joined(separator: ","))
        }
        if platform == "iOS" {
            settings["SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD"] = .string(destinations.contains("macWithiPadDesign") ? "YES" : "NO")
            settings["SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD"] = .string(destinations.contains("appleVisionWithiPadDesign") ? "YES" : "NO")
            settings["SUPPORTS_MACCATALYST"] = .string(destinations.contains("macCatalyst") ? "YES" : "NO")
        }
        for entry in Self.deploymentSettings {
            if let version = target.deploymentTargets[entry.platform] {
                settings[entry.setting] = .string(version)
            }
        }
        return settings
    }

    /// `TARGETED_DEVICE_FAMILY`'s number for each destination that has one, in Tuist's order.
    static let deviceFamilies: [(destination: String, family: String)] = [
        ("iPhone", "1"), ("iPad", "2"), ("appleTv", "3"), ("appleWatch", "4"), ("macCatalyst", "6"), ("appleVision", "7"),
    ]

    /// The deployment-target setting for each of ProjectDescription's platform keys.
    static let deploymentSettings: [(platform: String, setting: String)] = [
        ("iOS", "IPHONEOS_DEPLOYMENT_TARGET"), ("macOS", "MACOSX_DEPLOYMENT_TARGET"), ("watchOS", "WATCHOS_DEPLOYMENT_TARGET"),
        ("tvOS", "TVOS_DEPLOYMENT_TARGET"), ("visionOS", "XROS_DEPLOYMENT_TARGET"),
    ]

    // MARK: - What Xcode makes of them

    /// The target's settings as Xcode evaluates the two levels for a build: the target's
    /// value, its `$(inherited)` the project's, and every `$(NAME)` the value of `NAME`,
    /// over what Xcode itself sets for every target (`provided`).
    static func evaluated(project: [String: TuistSettingValue], target: [String: TuistSettingValue],
                          provided: [String: String]) -> [String: String] {
        var levels: [[String: String]] = [provided]
        for level in [project, target] {
            var resolved: [String: String] = [:]
            let below = levels.last ?? [:]
            for key in level.keys.sorted() {
                guard let value = level[key] else {
                    continue
                }
                let text = value.text.replacingOccurrences(of: inherited, with: below[key] ?? "")
                resolved[key] = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            }
            levels.append(below.merging(resolved) { _, level in level })
        }
        let flattened = levels.last ?? [:]
        var result: [String: String] = [:]
        for key in flattened.keys.sorted() {
            result[key] = substituting(flattened[key] ?? "", in: flattened, depth: 0)
        }
        return result
    }

    /// `value` with each `$(NAME)` or `${NAME}` replaced by `NAME`'s value, itself
    /// substituted, to a few levels; a name nothing sets is left as it is. The one
    /// operator Tuist's defaults use, `:c99extidentifier`, is applied.
    static func substituting(_ value: String, in settings: [String: String], depth: Int) -> String {
        guard depth < 8, value.contains("$") else {
            return value
        }
        var result = ""
        var rest = Substring(value)
        while let start = rest.range(of: "$(") ?? rest.range(of: "${") {
            let closing: Character = rest[start].hasPrefix("$(") ? ")" : "}"
            guard let end = rest[start.upperBound...].firstIndex(of: closing) else {
                break
            }
            result += rest[..<start.lowerBound]
            let reference = String(rest[start.upperBound..<end])
            let parts = reference.split(separator: ":", maxSplits: 1).map(String.init)
            let name = parts.first ?? reference
            if let named = settings[name] {
                let resolved = substituting(named, in: settings, depth: depth + 1)
                result += parts.count > 1 && parts[1] == "c99extidentifier" ? c99ExtendedIdentifier(resolved) : resolved
            } else {
                result += "$(" + reference + ")"
            }
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }

    /// Xcode's `:c99extidentifier`: what is not a letter, a digit or `_` becomes `_`, and a
    /// leading digit gains a `_` before it.
    static func c99ExtendedIdentifier(_ value: String) -> String {
        var result = String(value.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        if let first = result.first, first.isNumber {
            result = "_" + result
        }
        return result
    }
}
