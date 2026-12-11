//
//  TuistGeneratedInfoPlist.swift
//  SemelTuist
//
//  The Info.plist `tuist generate` writes into `Derived/InfoPlists` for a target whose
//  manifest says `.extendingDefault(with:)` or `.dictionary(…)` (the design's "mapper 2",
//  `InfoPlistContentProvider` and `GenerateInfoPlistProjectMapper`). Tuist writes the
//  file and points `INFOPLIST_FILE` at it; Xcode then processes it as any project's own
//  file. Semel writes no file: the entries are the keys of the target's
//  `InfoPlistBuilder`, whose `$(VAR)` references the target's settings resolve.

import Foundation
import SemelApple

enum TuistGeneratedInfoPlist {

    /// Where Tuist writes a target's generated plist, relative to the project's folder.
    static func derivedPath(targetName: String) -> String {
        "Derived/InfoPlists/\(targetName)-Info.plist"
    }

    /// The entries Tuist generates for `target`: its defaults for the product and the
    /// platform with `extendedWith` laid over them; nil for a library, which has no plist.
    static func defaultContent(target: TuistTarget, extendedWith: [String: PlistValue]) -> [String: PlistValue]? {
        if target.product == .staticLibrary || target.product == .dynamicLibrary {
            return nil
        }
        var content: [String: PlistValue] = [
            "CFBundleDevelopmentRegion":     .string("$(DEVELOPMENT_LANGUAGE)"),
            "CFBundleIdentifier":            .string("$(PRODUCT_BUNDLE_IDENTIFIER)"),
            "CFBundleInfoDictionaryVersion": .string("6.0"),
            "CFBundleName":                  .string("$(PRODUCT_NAME)"),
            "CFBundleShortVersionString":    .string("1.0"),
            "CFBundleVersion":               .string("1"),
        ]
        if let packageType = packageType(of: target.product) {
            content["CFBundlePackageType"] = .string(packageType)
        }
        if target.product != .bundle {
            content["CFBundleExecutable"] = .string("$(EXECUTABLE_NAME)")
        }
        let platforms = Set(target.destinations.compactMap(TuistBuildSettings.platformName(ofDestination:)))
        if target.product == .app && platforms.contains("iOS") {
            content.merge(iOSApplication(supportsIPad: target.destinations.contains("iPad"))) { _, new in new }
        }
        if target.product == .app && platforms.contains("macOS") {
            content.merge(["CFBundleIconFile": .string(""),
                           "LSMinimumSystemVersion": .string("$(MACOSX_DEPLOYMENT_TARGET)"),
                           "NSMainStoryboardFile": .string("Main"),
                           "NSPrincipalClass": .string("NSApplication")]) { _, new in new }
        }
        if platforms.contains("macOS") {
            content["NSHumanReadableCopyright"] = .string("Copyright ©. All rights reserved.")
        }
        content.merge(extendedWith) { _, extended in extended }
        return content
    }

    /// `InfoPlistContentProvider.bundlePackageType`.
    static func packageType(of product: TuistProduct) -> String? {
        switch product {
        case .app, .appClip:                                   return "APPL"
        case .unitTests, .uiTests, .bundle:                    return "BNDL"
        case .staticFramework, .framework:                     return "FMWK"
        case .appExtension, .stickerPackExtension, .messagesExtension, .xpc, .extensionKitExtension:
            return "XPC!"
        case .watch2App, .watch2AppContainer, .watch2Extension, .tvTopShelfExtension:
            return "$(PRODUCT_BUNDLE_PACKAGE_TYPE)"
        case .systemExtension:                                 return "SYSX"
        case .staticLibrary, .dynamicLibrary, .commandLineTool, .macro:
            return nil
        }
    }

    /// `InfoPlistContentProvider.iosApp`.
    static func iOSApplication(supportsIPad: Bool) -> [String: PlistValue] {
        var content: [String: PlistValue] = [
            "LSRequiresIPhoneOS": .boolean(true),
            "UIRequiredDeviceCapabilities": .array([.string("armv7")]),
            "UISupportedInterfaceOrientations": .array([.string("UIInterfaceOrientationPortrait"),
                                                        .string("UIInterfaceOrientationLandscapeLeft"),
                                                        .string("UIInterfaceOrientationLandscapeRight")]),
            "UIApplicationSceneManifest": .dictionary(["UIApplicationSupportsMultipleScenes": .boolean(false),
                                                       "UISceneConfigurations": .dictionary([:])]),
        ]
        if supportsIPad {
            content["UISupportedInterfaceOrientations~ipad"] = .array([.string("UIInterfaceOrientationPortrait"),
                                                                      .string("UIInterfaceOrientationPortraitUpsideDown"),
                                                                      .string("UIInterfaceOrientationLandscapeLeft"),
                                                                      .string("UIInterfaceOrientationLandscapeRight")])
        }
        return content
    }
}
