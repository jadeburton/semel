//
//  XcodeFrameworkEmitter.swift
//  SemelApple
//
//  A framework target another project of the workspace builds, which an application
//  links and embeds through a reference proxy (B-77 item 4): Sequel Ace's `SPMySQL` and
//  `QueryKit`. What the framework's project says of it is read here into an `AppleTarget`,
//  which `AppleTargetEmitter.frameworkBlocks(for:)` builds.

import Foundation
import SemelNodeKit

extension XcodeFormulaEmitter {

    /// A framework target of a referenced project, with what its build needs: the
    /// emitter over its own project, its settings, and the product the application names.
    struct BuiltFramework {
        let product: XcodeProject.BuiltProduct
        /// An emitter over the framework's project, whose folder its paths are relative to.
        let emitter: XcodeFormulaEmitter
        let target: XcodeProject.Target
        let settings: XcodeBuildSettings

        /// `builtFramework_SPMySQL`: the func whose tree is `SPMySQL.framework/…`.
        var function: String {
            AppleTargetEmitter.frameworkFunction(for: product.fileName)
        }
    }

    /// `framework` as the layer builds it: its listed Swift and C-family sources, its
    /// headers phase, the SDK's frameworks and libraries and the project's libraries it
    /// links, its plain resources and what a phase copies beside its executable.
    func appleTarget(for framework: BuiltFramework) throws -> AppleTarget {
        let target = framework.target
        let settings = framework.settings
        let projectFolder = build.projectFolder
        var appleTarget = AppleTarget(name: target.name, product: .framework, productFileName: framework.product.fileName,
                                      projectFolder: projectFolder, settings: settings)
        // Named for the framework, not the target, so a framework project's target that
        // shares a name with one of the application's funcs keeps its own.
        appleTarget.functionStem = FormulaIdentifier.sanitized((framework.product.fileName as NSString).deletingPathExtension) + "_framework"
        let identity = try TargetIdentity(target: appleTarget, settings: settings, sdk: build.sdk)

        let everyListedSource = target.sourcePaths(forSDK: build.sdk).filter { !AppleFileRules.isDocumentationOnly($0) }
        let listedSwift   = everyListedSource.filter { $0.hasSuffix(".swift") }
        let listedCFamily = everyListedSource.filter(AppleFileRules.isCFamilySource)
        let listedOther   = everyListedSource.filter { !$0.hasSuffix(".swift") && !AppleFileRules.isCFamilySource($0) }
        guard listedOther.isEmpty else {
            throw XcodeProjectError.unsupportedSources(target: target.name, files: listedOther)
        }
        appleTarget.swiftSources = listedSwift.map { AppleTarget.File(key: $0, path: "\(projectFolder)/\($0)") }
        appleTarget.objectiveC = objectiveCSources(of: target, identity: identity, in: [], settings: settings,
                                                   listing: { _ in nil }, listed: listedCFamily)
        appleTarget.sdkFrameworks = target.frameworks
        appleTarget.sdkLibraries = target.linkedFiles.sdkLibraries
        appleTarget.libraryFiles = target.linkedFiles.libraries
        appleTarget.publicHeaders = target.publicHeaders
        appleTarget.privateHeaders = target.privateHeaders
        appleTarget.executableCopies = target.executableCopies
        let ownInfoPlist = settings["INFOPLIST_FILE"].map(AppleTargetEmitter.projectRelativePath)
        if let ownInfoPlist, !ownInfoPlist.isEmpty {
            appleTarget.infoPlistFile = "\(projectFolder)/\(ownInfoPlist)"
        }
        appleTarget.resources.copiedFiles = target.resourcePaths(forSDK: build.sdk).filter {
            AppleFileRules.isPlainResource($0) && $0 != ownInfoPlist
        }.map { AppleTarget.File(key: ($0 as NSString).lastPathComponent, path: "\(projectFolder)/\($0)") }
        return appleTarget
    }
}
